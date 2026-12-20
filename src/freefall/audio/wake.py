"""Deterministic offline wake-phrase, live-handoff, and voice-approval matcher.

Zero LLM, decider, or network calls. Designed to run on local speech-to-text
transcripts (e.g. Parakeet v3) inside `Session._wake_loop`.
"""

from __future__ import annotations

import re
import unicodedata
from dataclasses import dataclass
from typing import Literal, Sequence

from .utterance import clean_transcript, is_stop

DEFAULT_WAKE_WORDS: tuple[str, ...] = (
    "hey freefall",
    "okay freefall",
    "ok freefall",
    "freefall",
)

# Parakeet v3 phonetic variants of "freefall" (1-word and 2-word forms).
_PHONETIC_SINGLE: frozenset[str] = frozenset(
    {
        "freefall",
        "freefull",
        "freefal",
        "freefault",
        "prefall",
        "threefall",
        "freehall",
    }
)
_PHONETIC_PAIR: frozenset[tuple[str, str]] = frozenset(
    {
        ("free", "fall"),
        ("free", "full"),
        ("free", "fault"),
        ("free", "faults"),
        ("three", "fall"),
        ("free", "hall"),
    }
)
# Common 2-word English phrases that happen to be edit-distance 1 from "freefall"
# when concatenated, which must never trigger a fuzzy wake.
_FUZZY_PAIR_BLOCKLIST: frozenset[tuple[str, str]] = frozenset(
    {
        ("free", "all"),
    }
)

# Optional leading fillers allowed immediately before a wake phrase.
LEADING_FILLERS: frozenset[str] = frozenset({"um", "uh", "yo", "so", "please"})

_GO_LIVE_PHRASES: frozenset[str] = frozenset(
    {
        "go live",
        "start live",
        "start live mode",
        "live mode",
        "enter live",
        "enter live mode",
        "talk live",
        "let's talk live",
        "lets talk live",
    }
)

_LIVE_STOP_PHRASES: frozenset[str] = frozenset(
    {
        "stop live",
        "stop live mode",
        "exit live",
        "exit live mode",
        "end live",
        "end live mode",
        "leave live",
        "leave live mode",
        "back to local",
        "go back to local",
        "go back to sleep",
        "back to sleep",
        "stop listening",
        "you can stop listening",
        "go to sleep",
        "you can go to sleep",
        "standby",
        "go on standby",
        "go to standby",
        "stand down",
        "end session",
        "stop session",
    }
)

_DISMISS_PHRASES: frozenset[str] = frozenset(
    {
        "thanks",
        "thank you",
        "never mind",
        "nevermind",
        "that's all",
        "thats all",
        "that is all",
        "all good",
        "cancel",
        "nothing",
        "no thanks",
        "im good",
        "i'm good",
        "stop listening",
        "go to sleep",
        "sleep",
        "mute",
        "mute yourself",
        "be quiet",
        "quiet",
        "stand down",
    }
)

_FOLLOWUP_FILLERS: frozenset[str] = frozenset(
    {
        "okay",
        "ok",
        "cool",
        "yeah",
        "yep",
        "nice",
        "alright",
        "all right",
        "got it",
        "sure",
        "hmm",
        "hm",
        "um",
        "uh",
        "uh huh",
        "right",
        "mm",
        "mhm",
    }
)

_APPROVE_PHRASES: frozenset[str] = frozenset(
    {
        "approve",
        "approved",
        "send it",
        "send",
        "yes",
        "yes send it",
        "confirm",
        "confirmed",
        "go ahead",
        "do it",
        "proceed",
    }
)

_REJECT_PHRASES: frozenset[str] = frozenset(
    {
        "reject",
        "cancel",
        "cancel it",
        "no",
        "no cancel",
        "don't send",
        "dont send",
        "don't send it",
        "dont send it",
        "don't",
        "dont",
        "stop",
        "abort",
        "deny",
        "never mind",
        "nevermind",
    }
)

_BARE_FOLLOWUP_REJECT: frozenset[str] = frozenset(
    {
        "cancel",
        "cancel it",
        "don't send",
        "dont send",
        "don't send it",
        "dont send it",
        "reject",
        "abort",
        "never mind",
        "nevermind",
        "stop",
    }
)

_TOKEN_RE = re.compile(r"[A-Za-z0-9'\u2019-]+")
_ALPHA_RE = re.compile(r"[^a-z]+")


@dataclass(frozen=True)
class WakeMatch:
    kind: Literal["command", "armed", "go_live", "stop_live", "dismiss", "stop"]
    text: str = ""
    matched_wake: str = ""


def _norm_token(tok: str) -> str:
    s = unicodedata.normalize("NFD", tok.replace("\u2019", "'").lower())
    s = "".join(ch for ch in s if unicodedata.category(ch) != "Mn")
    return s.strip("'-")


def _collapse_alpha(s: str) -> str:
    return _ALPHA_RE.sub("", _norm_token(s))


def _norm_phrase(text: str) -> str:
    s = unicodedata.normalize("NFD", (text or "").replace("\u2019", "'").lower())
    s = "".join(
        " " if unicodedata.category(ch)[0] == "P" and ch != "'" else ch
        for ch in s
        if unicodedata.category(ch) != "Mn"
    )
    return " ".join(s.split()).strip(" '")


def _levenshtein_le1(a: str, b: str) -> bool:
    """True iff Levenshtein edit distance between `a` and `b` is <= 1."""
    la, lb = len(a), len(b)
    if abs(la - lb) > 1:
        return False
    if a == b:
        return True
    if la == lb:
        diffs = 0
        for ca, cb in zip(a, b):
            if ca != cb:
                diffs += 1
                if diffs > 1:
                    return False
        return diffs <= 1
    short, long = (a, b) if la < lb else (b, a)
    i = j = 0
    skipped = False
    while i < len(short) and j < len(long):
        if short[i] == long[j]:
            i += 1
            j += 1
        elif skipped:
            return False
        else:
            skipped = True
            j += 1
    return True


def _is_freefall_word(tok: str) -> bool:
    """True when one token matches 'freefall', a Parakeet phonetic variant, or
    edit-distance <= 1 against 'freefall' on collapsed length >= 7."""
    c = _collapse_alpha(tok)
    if not c:
        return False
    if c in _PHONETIC_SINGLE:
        return True
    if len(c) >= 7 and _levenshtein_le1(c, "freefall"):
        return True
    return False


def _is_freefall_pair(tok1: str, tok2: str) -> bool:
    """True when two consecutive tokens match an explicit 2-word phonetic
    variant of 'freefall' (no open-ended Levenshtein-1 over arbitrary pairs)."""
    c1, c2 = _collapse_alpha(tok1), _collapse_alpha(tok2)
    if not c1 or not c2:
        return False
    return (c1, c2) in _PHONETIC_PAIR


def _tokenize_with_spans(text: str) -> list[tuple[str, int, int]]:
    out: list[tuple[str, int, int]] = []
    for m in _TOKEN_RE.finditer(text):
        norm = _norm_token(m.group(0))
        if norm:
            out.append((norm, m.start(), m.end()))
    return out


def _strip_remainder(text: str, end_pos: int) -> str:
    rem = text[end_pos:]
    rem = re.sub(r"^[\s,.:;!?—–-]+", "", rem)
    return rem.strip()


def _match_wake_prefix(
    text: str,
    wake_words: Sequence[str] = DEFAULT_WAKE_WORDS,
    *,
    allow_bare_fuzzy: bool = True,
) -> tuple[str, str] | None:
    """If `text` starts with optional fillers + a wake phrase, return
    `(matched_wake, remainder)`; otherwise None."""
    tokens = _tokenize_with_spans(text)
    if not tokens:
        return None
    idx = 0
    while idx < len(tokens) and tokens[idx][0] in LEADING_FILLERS:
        idx += 1
    if idx >= len(tokens):
        return None

    # Parse configured wake words into normalized word tuples, longest first.
    parsed_wakes: list[tuple[str, tuple[str, ...]]] = []
    has_freefall_wake = False
    freefall_prefixes: list[tuple[str, ...]] = []
    allow_bare_freefall = False
    for raw_w in wake_words:
        words = tuple(_norm_token(w) for w in _TOKEN_RE.findall(raw_w) if _norm_token(w))
        if not words:
            continue
        parsed_wakes.append((raw_w, words))
        if words[-1] == "freefall":
            has_freefall_wake = True
            if len(words) == 1:
                allow_bare_freefall = True
            else:
                freefall_prefixes.append(words[:-1])

    # 1. Exact token match against configured wake words (longest first).
    parsed_wakes.sort(key=lambda item: len(item[1]), reverse=True)
    for raw_w, words in parsed_wakes:
        n = len(words)
        if idx + n <= len(tokens) and tuple(t[0] for t in tokens[idx : idx + n]) == words:
            end_pos = tokens[idx + n - 1][2]
            return raw_w, _strip_remainder(text, end_pos)

    # 2. Phonetic & edit-distance <= 1 variants of "freefall" (only when a
    #    configured wake word uses "freefall").
    if has_freefall_wake:
        # Try prefixed variants first (longest prefix first, e.g. "hey" + "free fall").
        freefall_prefixes.sort(key=len, reverse=True)
        for prefix in freefall_prefixes:
            pn = len(prefix)
            if idx + pn < len(tokens) and tuple(t[0] for t in tokens[idx : idx + pn]) == prefix:
                pos = idx + pn
                if pos + 1 < len(tokens) and _is_freefall_pair(tokens[pos][0], tokens[pos + 1][0]):
                    matched = " ".join(prefix) + " freefall"
                    return matched, _strip_remainder(text, tokens[pos + 1][2])
                if _is_freefall_word(tokens[pos][0]):
                    matched = " ".join(prefix) + " freefall"
                    return matched, _strip_remainder(text, tokens[pos][2])

        # Try bare phonetic/fuzzy "freefall" if configured and permitted.
        if allow_bare_freefall and allow_bare_fuzzy:
            if idx + 1 < len(tokens) and _is_freefall_pair(tokens[idx][0], tokens[idx + 1][0]):
                return "freefall", _strip_remainder(text, tokens[idx + 1][2])
            if _is_freefall_word(tokens[idx][0]):
                return "freefall", _strip_remainder(text, tokens[idx][2])

    return None


def is_live_stop_phrase(text: str, *, wake_words: Sequence[str] = DEFAULT_WAKE_WORDS) -> bool:
    """True when `text` asks to exit Live mode back to local wake listening."""
    cleaned = clean_transcript(text)
    if not cleaned:
        return False
    # Strip optional wake prefix first (e.g. "hey freefall stop live").
    wake = _match_wake_prefix(cleaned, wake_words)
    core = wake[1] if wake is not None and wake[1] else cleaned
    norm = _norm_phrase(core)
    # Strip leading fillers ("okay", "ok", "all right", "um", etc.) and trailing "please".
    words = norm.split()
    live_stop_fillers = LEADING_FILLERS | {"okay", "ok", "alright", "hey"}
    while words:
        if words[:2] == ["all", "right"]:
            del words[:2]
        elif words[0] in live_stop_fillers:
            words.pop(0)
        else:
            break
    while words and words[-1] == "please":
        words.pop()
    return " ".join(words) in _LIVE_STOP_PHRASES


def _strip_polite_ends(norm: str) -> str:
    words = norm.split()
    while words and words[0] in LEADING_FILLERS:
        words.pop(0)
    while words and words[-1] == "please":
        words.pop()
    return " ".join(words)


def match_wake(
    text: str,
    *,
    wake_words: Sequence[str] = DEFAULT_WAKE_WORDS,
    in_followup: bool = False,
    armed: bool = False,
    busy: bool = False,
) -> WakeMatch | None:
    """Match a local STT transcript against wake words, follow-up window, or
    busy stop command. Returns None for ambient speech not addressed to Freefall."""
    cleaned = clean_transcript(text)
    if not cleaned:
        return None

    wake = _match_wake_prefix(cleaned, wake_words)
    if wake is not None:
        matched_wake, remainder = wake
        if not remainder:
            return WakeMatch("armed", text="", matched_wake=matched_wake)
        norm_rem = _strip_polite_ends(_norm_phrase(remainder))
        if not norm_rem:
            return WakeMatch("armed", text="", matched_wake=matched_wake)
        if norm_rem in _LIVE_STOP_PHRASES:
            return WakeMatch("stop_live", text="", matched_wake=matched_wake)
        if norm_rem in _GO_LIVE_PHRASES:
            return WakeMatch("go_live", text="", matched_wake=matched_wake)
        if norm_rem in _DISMISS_PHRASES:
            return WakeMatch("dismiss", text="", matched_wake=matched_wake)
        if is_stop(remainder):
            return WakeMatch("stop", text="", matched_wake=matched_wake)
        return WakeMatch("command", text=remainder, matched_wake=matched_wake)

    # No wake prefix matched.
    if busy and is_stop(cleaned):
        return WakeMatch("stop", text="", matched_wake="")

    if in_followup:
        norm = _strip_polite_ends(_norm_phrase(cleaned))
        if not norm:
            return None
        if norm in _FOLLOWUP_FILLERS:
            return None
        if norm in _DISMISS_PHRASES:
            return WakeMatch("dismiss", text="", matched_wake="")
        if norm in _LIVE_STOP_PHRASES:
            return WakeMatch("stop_live", text="", matched_wake="")
        if armed and norm in _GO_LIVE_PHRASES:
            return WakeMatch("go_live", text="", matched_wake="")
        if is_stop(cleaned):
            return WakeMatch("stop", text="", matched_wake="")
        return WakeMatch("command", text=cleaned, matched_wake="")

    return None


def match_approval(
    text: str,
    *,
    wake_words: Sequence[str] = DEFAULT_WAKE_WORDS,
    in_followup: bool = False,
) -> Literal["approve", "reject"] | None:
    """Match a spoken confirmation reply for a pending safety confirmation.

    Security invariant:
    - Approval STRICTLY requires a prefixed wake phrase or exact non-fuzzy
      wake match (e.g. "hey freefall send it", "hey freefall approve",
      "hey freefall yes"). Bare "yes" / "ok" and bare fuzzy/phonetic wake
      variants NEVER approve, even inside the follow-up window.
    - Emergency stop words (is_stop(), English + i18n) ALWAYS reject a pending
      confirmation regardless of wake prefix or follow-up state.
    - Other rejection phrases allow wake-prefixed reject ("hey freefall don't
      send") OR bare reject ("don't send") when `in_followup=True` (fail-closed).
    """
    cleaned = clean_transcript(text)
    if not cleaned:
        return None

    if is_stop(cleaned):
        return "reject"

    wake = _match_wake_prefix(cleaned, wake_words, allow_bare_fuzzy=False)
    if wake is not None:
        _, remainder = wake
        if not remainder:
            return None
        if is_stop(remainder):
            return "reject"
        norm_rem = _strip_polite_ends(_norm_phrase(remainder))
        if norm_rem in _REJECT_PHRASES:
            return "reject"
        if norm_rem in _APPROVE_PHRASES:
            return "approve"
        return None

    if in_followup:
        norm = _strip_polite_ends(_norm_phrase(cleaned))
        if norm in _BARE_FOLLOWUP_REJECT:
            return "reject"

    return None
