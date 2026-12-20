"""Resolve a spoken target ("the search field", "the second result") to a point.

Order, cheapest first:
1. the accessibility tree from the client (zero model cost, a few ms);
2. a grounding model on the newest frame (configurable: Gemini computer use,
   any vision model through a provider spec, or a local MLX/LM Studio server
   through `openai-compatible:` / `lmstudio:`).

The live model never sends raw coordinates it is unsure of: it names the
target and this module finds it.
"""

from __future__ import annotations

import asyncio
from contextlib import suppress
import re
import sys
import time
from dataclasses import dataclass
from typing import Any, Awaitable, Callable

from ..commands import POINTER, Command, parse_line
from ..elements import ElementStore, ElementTable
from ..providers.base import Message
from ..redact import redact
from ..types import Frame

TEXT_ROLES = {"AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"}
BUTTON_ROLES = {
    "AXButton",
    "AXMenuButton",
    "AXPopUpButton",
    "AXLink",
    "AXCheckBox",
    "AXRadioButton",
    "AXTab",
    "AXMenuItem",
}
ROLE_WORDS: dict[str, set[str]] = {
    "field": TEXT_ROLES,
    "box": TEXT_ROLES,
    "input": TEXT_ROLES,
    "textbox": TEXT_ROLES,
    "searchbox": TEXT_ROLES,
    "bar": TEXT_ROLES,
    "button": BUTTON_ROLES,
    "link": {"AXLink"},
    "checkbox": {"AXCheckBox"},
    "tab": {"AXTab", "AXRadioButton"},
    "menu": {"AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXMenuBarItem"},
}
ROLE_SUFFIXES: tuple[str, ...] = ("button", "field", "input", "menu", "link", "box", "bar", "tab")
_COMPOUND_NO_SPLIT: frozenset[str] = frozenset(
    {
        "dropbox",
        "outbox",
        "inbox",
        "sandbox",
        "mailbox",
        "checkbox",
        "combobox",
        "listbox",
        "spinbox",
        "toolbox",
        "navbar",
        "menubar",
        "sidebar",
        "toolbar",
        "titlebar",
        "statusbar",
        "scrollbar",
        "taskbar",
        "tabbar",
        "crontab",
        "newtab",
        "hyperlink",
        "permalink",
        "backlink",
        "symlink",
    }
)
SPATIAL_WORDS: frozenset[str] = frozenset(
    {
        "left",
        "sidebar",
        "right",
        "top",
        "bottom",
        "header",
        "footer",
        "modal",
        "dialog",
        "toolbar",
        "tabbar",
    }
)
_SPATIAL_NOUNS: frozenset[str] = frozenset(
    {
        "side",
        "pane",
        "panel",
        "half",
        "area",
        "section",
        "column",
        "corner",
        "edge",
        "region",
    }
)
ORDINALS = {
    "first": 1,
    "1st": 1,
    "second": 2,
    "2nd": 2,
    "third": 3,
    "3rd": 3,
    "fourth": 4,
    "4th": 4,
    "fifth": 5,
    "5th": 5,
    "sixth": 6,
    "6th": 6,
    "seventh": 7,
    "eighth": 8,
    "ninth": 9,
    "tenth": 10,
    "last": -1,
}
STOP = {
    "the",
    "a",
    "an",
    "on",
    "in",
    "of",
    "to",
    "at",
    "for",
    "please",
    "that",
    "this",
    "it",
    "one",
    "item",
    "element",
    "named",
    "called",
    "labeled",
    "with",
    "list",
    "page",
    "screen",
    "click",
    "open",
    "press",
    "tap",
}
INTERACTIVE = (
    TEXT_ROLES | BUTTON_ROLES | {"AXCell", "AXRow", "AXMenuBarItem", "AXDisclosureTriangle", "AXImage", "AXStaticText"}
)


def words(text: str) -> list[str]:
    out = []
    for w in re.findall(r"[a-z0-9]+", text.lower()):
        out.append(w[:-1] if len(w) > 3 and w.endswith("s") and not w.endswith("ss") else w)
    return out


@dataclass
class Found:
    x: int
    y: int
    label: str
    via: str  # "ax" | "grounder:<name>"
    ms: float
    score: float = 1.0
    role: str = ""
    ax_ms: float = 0.0
    grounder_ms: float = 0.0

    def as_dict(self) -> dict[str, Any]:
        return {
            "x": self.x,
            "y": self.y,
            "label": self.label,
            "via": self.via,
            "ms": round(self.ms, 1),
            "ax_ms": round(self.ax_ms, 1),
            "grounder_ms": round(self.grounder_ms, 1),
        }


_OMNIBOX_ALLOW = {"address", "url", "omnibox", "location"}
_OMNIBOX_NEUTRAL = {"search", "and", "chrome", "browser", "top", "main"}
_PASSIVE_STATUS_TEXT = re.compile(
    r"^(?:synced|updated|saved|loading|saving|last\s+seen)\b"
    r"|\b(?:synced|updated|saved)\s+\d+[smhd]\s+ago\b"
    r"|\b\d+[smhd]\s+ago\b",
    re.I,
)
_CONTROL_NOUNS = {
    "button",
    "btn",
    "icon",
    "arrow",
    "chevron",
    "dropdown",
}
_TOGGLE_NOUNS = {"checkbox", "toggle", "switch"}
_INPUT_TARGET_PREFIXES = ("message ", "ask ", "reply to ", "type ")
_TRANSIENT_STREAM_ERRORS = {"WriteError", "ReadError", "RemoteProtocolError", "ConnectError", "ProtocolError"}


def _subrole_text(subrole: Any) -> str:
    s = str(subrole or "").strip()
    if not s:
        return ""
    stripped = re.sub(r"^AX(?=[A-Z])", "", s)
    spaced = re.sub(r"([a-z0-9])([A-Z])", r"\1 \2", stripped)
    return f"{s} {spaced}" if spaced != s else s


def candidate_text(c: dict) -> str:
    parts = [str(c.get(k) or "") for k in ("title", "label", "placeholder", "id")]
    title_label = f"{c.get('title') or ''} {c.get('label') or ''}".lower()
    if "address and search" in title_label:
        parts.append("url omnibox location")
    sub = _subrole_text(c.get("subrole"))
    if sub:
        parts.append(sub)
    val = str(c.get("value") or "")
    val_low = val.strip().lower()
    if val and c.get("role") not in TEXT_ROLES and not val_low.startswith(("http://", "https://", "www.")):
        parts.append(val)
    return " ".join(parts)


def describe(c: dict) -> str:
    name = next((c[k] for k in ("title", "label", "placeholder", "id") if c.get(k)), "")
    return f"{c.get('role', '')} '{name}'".strip()


def _edit_distance_le1(a: str, b: str) -> bool:
    """True when Levenshtein edit distance between `a` and `b` is <= 1."""
    la, lb = len(a), len(b)
    if abs(la - lb) > 1:
        return False
    if la == lb:
        diffs = 0
        for ca, cb in zip(a, b):
            if ca != cb:
                diffs += 1
                if diffs > 1:
                    return False
        return True
    if la > lb:
        a, b = b, a
        la, lb = lb, la
    i = j = 0
    skipped = False
    while i < la and j < lb:
        if a[i] == b[j]:
            i += 1
            j += 1
        elif not skipped:
            skipped = True
            j += 1
        else:
            return False
    return True


def _token_match_score(w: str, cw: set[str]) -> tuple[float, bool]:
    if w in cw or any(x.startswith(w) or w.startswith(x) for x in cw if len(x) > 2):
        return 1.0, False
    if len(w) >= 4:
        w_ph = w.replace("ph", "f") if "ph" in w else None
        for x in cw:
            if len(x) < 4:
                continue
            if (w_ph is not None or "ph" in x) and (w_ph or w) == x.replace("ph", "f"):
                return 0.95, True
            if len(w) >= 6 and len(x) >= 6 and _edit_distance_le1(w, x):
                return 0.95, True
    return 0.0, False


def _spatial_prior(c: dict, spatial: list[str], vw: float, vh: float) -> float:
    if not spatial:
        return 0.0
    cx = c.get("x", 0) + c.get("w", 0) / 2.0
    cy = c.get("y", 0) + c.get("h", 0) / 2.0
    nx = max(0.0, min(1.0, cx / vw))
    ny = max(0.0, min(1.0, cy / vh))
    cw = set(words(candidate_text(c)))
    has_dialog = bool(str(c.get("dialog") or "").strip())
    total = 0.0
    for mod in spatial:
        if mod in ("left", "sidebar"):
            p = 1.0 - nx
        elif mod == "right":
            p = nx
        elif mod in ("top", "header", "toolbar", "tabbar"):
            p = 1.0 - ny
        elif mod in ("bottom", "footer"):
            p = ny
        elif mod in ("modal", "dialog"):
            dist = ((nx - 0.5) ** 2 + (ny - 0.5) ** 2) ** 0.5
            p = 1.0 if has_dialog else max(0.0, 1.0 - dist * 1.4)
        else:
            p = 0.5
        if mod in cw:
            p = min(1.0, p + 0.15)
        total += p
    return total / len(spatial)


def _is_text_input_priority(target: str, target_words: list[str], c: dict) -> bool:
    """True when `c` is a TEXT_ROLES element that should strongly outrank non-text
    controls (e.g. a message bubble Reply button when targeting "Message Alex"):
    1. Exact multi-word normalized `placeholder` match on a TEXT_ROLES element, OR
    2. Target starts with "message "/"ask "/"reply to "/"type " and matches a
       non-search TEXT_ROLES candidate's placeholder/title/label."""
    role = c.get("role")
    if role not in TEXT_ROLES:
        return False
    target_low = " ".join(target.strip().lower().split())
    if not target_low:
        return False
    target_norm = " ".join(words(target))
    placeholder_words = words(str(c.get("placeholder") or ""))
    placeholder_norm = " ".join(placeholder_words)
    ph_stripped = [
        w
        for w in placeholder_words
        if w not in STOP and w not in ORDINALS and w not in ROLE_WORDS and w not in SPATIAL_WORDS
    ]
    if placeholder_norm and (
        (
            target_norm
            and placeholder_norm == target_norm
            and (len(target_words) >= 2 or len(placeholder_words) >= 2)
        )
        or (len(target_words) >= 2 and ph_stripped and " ".join(target_words) == " ".join(ph_stripped))
    ):
        return True
    if target_low.startswith(_INPUT_TARGET_PREFIXES):
        target_set = set(target_words)
        wants_search = bool(target_set & {"search", "filter"})
        field_text = " ".join(str(c.get(k) or "") for k in ("placeholder", "title", "label"))
        fw = set(words(field_text))
        if not wants_search and (role == "AXSearchField" or bool(fw & {"search", "filter"})):
            return False
        if fw and target_words:
            hit = sum(_token_match_score(w, fw)[0] for w in target_words)
            if hit / len(target_words) >= 0.66:
                return True
    return False


def _score_candidate_detail(
    target_words: list[str],
    roles: set[str] | None,
    c: dict,
    *,
    require_interactive: bool = False,
    target_raw: str = "",
) -> tuple[float, bool]:
    role = c.get("role", "")
    cand_text = candidate_text(c)
    if role == "AXStaticText":
        if require_interactive:
            return 0.0, False
        if _PASSIVE_STATUS_TEXT.search(cand_text) and not _PASSIVE_STATUS_TEXT.search(" ".join(target_words)):
            return 0.0, False
    title_label = f"{c.get('title') or ''} {c.get('label') or ''}".lower()
    if "address and search" in title_label and target_words:
        if not any(w in _OMNIBOX_ALLOW for w in target_words) and any(w not in _OMNIBOX_NEUTRAL for w in target_words):
            return 0.0, False
    cw = set(words(cand_text))
    fuzzy_used = False
    if not target_words:
        s = 0.6 if roles else 0.0
    else:
        hits = [_token_match_score(w, cw) for w in target_words]
        hit = sum(sc for sc, _ in hits)
        fuzzy_used = any(fz for _, fz in hits)
        s = hit / len(target_words)
        # Prevent a partial generic match (e.g. "Amazon search bar" matching only
        # "search" on Chrome's "Address and search bar", or "close Ultimate AI
        # Cloud tab" matching only "close" on tab #1's X button) from hijacking
        # via the +0.3 role bonus. Require at least 2/3 of content words to hit
        # before letting role boost push a multi-word target over threshold.
        if len(target_words) >= 2 and s < 0.66:
            return min(s * 0.5, 0.45), not fuzzy_used
    if roles:
        s = s + 0.3 if role in roles else s * 0.5
    if target_raw and (roles is None or role in roles) and _is_text_input_priority(target_raw, target_words, c):
        s += 0.25
    if role == "AXStaticText":
        s *= 0.64
    elif role not in INTERACTIVE:
        s *= 0.6
    if c.get("w", 1) <= 0 or c.get("h", 1) <= 0:
        s = 0.0
    s = min(s, 1.0)
    if fuzzy_used:
        s *= 0.84
    return s, not fuzzy_used


def score_candidate(target_words: list[str], roles: set[str] | None, c: dict) -> float:
    return _score_candidate_detail(target_words, roles, c)[0]


def _norm_candidate_label(c: dict) -> str:
    raw = next((c.get(k) for k in ("title", "label", "placeholder") if c.get(k)), "")
    return " ".join(words(str(raw)))


def _adjacent_toggle(
    c: dict,
    candidates: list[dict],
    *,
    explicit_toggle: bool = False,
) -> dict | None:
    if c.get("role") != "AXStaticText":
        return None
    c_min_x = c.get("x", 0)
    c_max_x = c_min_x + c.get("w", 0)
    c_cy = c.get("y", 0) + c.get("h", 0) / 2.0
    c_lbl = _norm_candidate_label(c)
    min_left = -120 if explicit_toggle else -48
    max_left = 24 if explicit_toggle else 16
    best_cand: dict | None = None
    best_dist = float("inf")
    for cand in candidates:
        if cand is c or cand.get("role") not in {"AXCheckBox", "AXSwitch"}:
            continue
        if cand.get("w", 0) <= 0 or cand.get("h", 0) <= 0:
            continue
        # Never jump onto a toggle/checkbox that already carries a different label.
        cand_lbl = _norm_candidate_label(cand)
        if cand_lbl and cand_lbl != c_lbl and cand_lbl not in c_lbl and c_lbl not in cand_lbl:
            continue
        cand_cx = cand.get("x", 0) + cand.get("w", 0) / 2.0
        cand_cy = cand.get("y", 0) + cand.get("h", 0) / 2.0
        if abs(cand_cy - c_cy) > 14:
            continue
        left_gap = cand_cx - c_min_x
        right_gap = cand_cx - c_max_x
        if (min_left <= left_gap <= max_left) or (0 <= right_gap <= 48):
            dist = abs(left_gap) if (min_left <= left_gap <= max_left) else abs(right_gap)
            if dist < best_dist:
                best_dist = dist
                best_cand = cand
    return best_cand


def match_ax(
    target: str,
    candidates: list[dict],
    threshold: float = 0.5,
    *,
    frame_size: tuple[int, int] | None = None,
) -> tuple[dict, float] | None:
    """Best AX candidate for a description, with ordinals ("second result")
    and spatial priors ("sidebar Post button", "bottom Save")."""
    toks = words(target)
    ordinal = next((ORDINALS[t] for t in toks if t in ORDINALS), None)
    roles: set[str] | None = None
    all_cand_words = {w for c in candidates for w in words(candidate_text(c))}
    spatial: list[str] = []
    raw_content: list[str] = []
    for t in toks:
        if t in STOP or t in ORDINALS:
            continue
        if t in ROLE_WORDS:
            roles = (roles or set()) | ROLE_WORDS[t]
            continue
        if t in SPATIAL_WORDS:
            spatial.append(t)
            continue
        split_done = False
        if t not in all_cand_words and t not in _COMPOUND_NO_SPLIT:
            for suf in ROLE_SUFFIXES:
                if t.endswith(suf) and len(t) - len(suf) >= 3:
                    prefix = t[: -len(suf)]
                    if prefix not in STOP and prefix in all_cand_words:
                        raw_content.append(prefix)
                        roles = (roles or set()) | ROLE_WORDS[suf]
                        split_done = True
                        break
        if not split_done:
            raw_content.append(t)

    if raw_content and spatial:
        cand_word_sets = [set(words(candidate_text(c))) for c in candidates]
        core = [t for t in raw_content if t not in _SPATIAL_NOUNS]
        if core and len(core) < len(raw_content):
            core_set = set(core)
            raw_content = [
                t
                for t in raw_content
                if t not in _SPATIAL_NOUNS or any(core_set <= cw and t in cw for cw in cand_word_sets)
            ]
        kept_spatial: list[str] = []
        content = list(raw_content)
        raw_set = set(raw_content)
        for sw in spatial:
            if any(raw_set <= cw and sw in cw for cw in cand_word_sets):
                content.append(sw)
            else:
                kept_spatial.append(sw)
        spatial = kept_spatial
    elif raw_content:
        content = raw_content
    elif spatial:
        # Target consisted only of spatial qualifier(s) (e.g. "Sidebar"): match literally.
        content = list(spatial)
        spatial = []
    else:
        content = []

    if frame_size is not None and frame_size[0] > 0 and frame_size[1] > 0:
        vw, vh = float(frame_size[0]), float(frame_size[1])
    else:
        vw = float(max((c.get("x", 0) + max(c.get("w", 0), 1) for c in candidates), default=1280))
        vh = float(max((c.get("y", 0) + max(c.get("h", 0), 1) for c in candidates), default=800))
        vw, vh = max(vw, 1.0), max(vh, 1.0)

    explicit_toggle = any(t in _TOGGLE_NOUNS for t in toks)
    require_interactive = any(t in _CONTROL_NOUNS for t in toks)
    scored = []
    for c in candidates:
        eff_req = require_interactive
        eff_roles = roles
        if explicit_toggle and c.get("role") == "AXStaticText":
            if _adjacent_toggle(c, candidates, explicit_toggle=True) is not None:
                eff_roles = None
            else:
                eff_req = True
        s, ex = _score_candidate_detail(content, eff_roles, c, require_interactive=eff_req, target_raw=target)
        tp = (roles is None or c.get("role") in roles) and _is_text_input_priority(target, content, c)
        scored.append((s, ex, _spatial_prior(c, spatial, vw, vh), tp, c))
    eligible = [sc for sc in scored if sc[0] >= threshold]
    if not eligible:
        return None
    best = max(s for s, _, _, _, _ in eligible)
    if ordinal is None:
        if spatial:
            s, _ex, sp, top_tp, c = max(
                eligible,
                key=lambda sc: (
                    round(sc[0], 2) + sc[2] * 0.15,
                    sc[1],
                    sc[3],
                    sc[2],
                    sc[4].get("y", 0) if sc[3] else -sc[4].get("y", 0),
                ),
            )
            top_lbl = _norm_candidate_label(c)
            top_cx = c.get("x", 0) + c.get("w", 0) / 2
            top_cy = c.get("y", 0) + c.get("h", 0) / 2
            for sc, _cex, csp, cand_tp, cand in eligible:
                if cand is c or abs(s - sc) > 0.05 or _norm_candidate_label(cand) != top_lbl or (top_tp and not cand_tp):
                    continue
                if abs(sp - csp) <= 0.03:
                    cx = cand.get("x", 0) + cand.get("w", 0) / 2
                    cy = cand.get("y", 0) + cand.get("h", 0) / 2
                    if abs(cx - top_cx) > 24 or abs(cy - top_cy) > 24:
                        return None
            return (_adjacent_toggle(c, candidates, explicit_toggle=explicit_toggle) or c), s
        s, _ex, _, top_tp, c = max(
            eligible,
            key=lambda sc: (sc[0], sc[1], sc[3], sc[4].get("y", 0) if sc[3] else -sc[4].get("y", 0)),
        )
        top_lbl = _norm_candidate_label(c)
        top_cx = c.get("x", 0) + c.get("w", 0) / 2
        top_cy = c.get("y", 0) + c.get("h", 0) / 2
        for sc, _cex, _, cand_tp, cand in eligible:
            if cand is c or best - sc > 0.05 or _norm_candidate_label(cand) != top_lbl or (top_tp and not cand_tp):
                continue
            cx = cand.get("x", 0) + cand.get("w", 0) / 2
            cy = cand.get("y", 0) + cand.get("h", 0) / 2
            if abs(cx - top_cx) > 24 or abs(cy - top_cy) > 24:
                return None
        return (_adjacent_toggle(c, candidates) or c), s
    # Ordinals: among good matches, filter by spatial region when specified,
    # keep the most common role (rows of results rather than the heading that
    # also says "results"), then count in reading order.
    group = [(s, sp, c) for s, _ex, sp, _tp, c in eligible if s >= best - 0.15]
    if spatial and group:
        max_sp = max(sp for _, sp, _ in group)
        in_region = [(s, sp, c) for s, sp, c in group if sp >= max(0.5, max_sp - 0.25)]
        if in_region:
            group = in_region
    counts: dict[str, int] = {}
    for _, _, c in group:
        counts[c.get("role", "")] = counts.get(c.get("role", ""), 0) + 1
    role = max(counts, key=lambda r: (counts[r], r in INTERACTIVE and r != "AXStaticText"))
    ordered = sorted(
        (c for _, _, c in group if c.get("role", "") == role), key=lambda c: (round(c.get("y", 0) / 8), c.get("x", 0))
    )
    if not ordered:
        return None
    i = len(ordered) - 1 if ordinal == -1 else ordinal - 1
    if i >= len(ordered):
        return None
    return ordered[i], best


class ProviderGrounder:
    """Ask a vision model for one `click X Y` line on the newest frame.

    Works with `gemini-computer-use:<model>` (native computer-use actions on
    a 0-999 grid, mapped back to frame pixels by the adapter), any provider
    that takes images, and local servers (MLX via `mlx_vlm.server` or LM
    Studio) through `openai-compatible:` / `lmstudio:` specs.
    """

    def __init__(self, spec: str, config):
        from ..providers import get_provider

        self.spec = spec
        self.provider = get_provider(spec, config)
        self.name = spec
        self.calls = 0
        self.input_tokens = 0
        self.output_tokens = 0

    async def locate(self, target: str, frame: Frame) -> tuple[int, int] | None:
        from ..commands import GRID, NORM1000, coordinate_space, grid_to_frame

        grid = coordinate_space(self.provider) == NORM1000  # e.g. Gemini models point on a 0-1000 grid
        units = (
            f"on a 0-{GRID} grid (0 0 top-left, {GRID} {GRID} bottom-right)"
            if grid
            else f"in screenshot pixels (the screenshot is {frame.width}x{frame.height})"
        )
        prompt = (
            f"Click the center of: {target}.\n"
            f'Reply with exactly one line `click X Y` {units}, or `say "not found"` if it is not visible.'
        )
        msgs = [
            Message("system", "You are a GUI grounding model. Output one command line only."),
            Message("user", prompt),
        ]
        text = ""
        buf = ""
        self.calls += 1
        spec = getattr(self, "spec", getattr(self, "name", "grounder"))

        def _parse_pointer(line: str) -> tuple[int, int] | None:
            if grid:
                p = parse_line(line, width=GRID + 1, height=GRID + 1)
                p = grid_to_frame(p, frame.width, frame.height) if isinstance(p, Command) else p
            else:
                p = parse_line(line, width=frame.width, height=frame.height)
            if isinstance(p, Command) and p.verb in POINTER and "x" in p.args:
                return int(p.args["x"]), int(p.args["y"])
            return None

        def _record_tokens() -> None:
            t = getattr(self.provider, "timing", None)
            self.input_tokens += getattr(t, "input_tokens", 0) or 0
            self.output_tokens += getattr(t, "output_tokens", 0) or 0

        for attempt in range(2):
            stream = None
            try:
                stream = self.provider.stream(msgs, images=[frame], max_tokens=48)
                async for chunk in stream:
                    text += chunk
                    buf += chunk
                    while "\n" in buf:
                        line, buf = buf.split("\n", 1)
                        pt = _parse_pointer(line)
                        if pt is not None:
                            _record_tokens()
                            return pt
                break
            except Exception as exc:
                if attempt == 0 and not text and type(exc).__name__ in _TRANSIENT_STREAM_ERRORS:
                    detail = " ".join(redact(f"{type(exc).__name__}: {exc}").split())[:120]
                    print(f"[grounder] {spec} RETRY target={target!r}: {detail}", file=sys.stderr, flush=True)
                    continue
                detail = " ".join(redact(f"{type(exc).__name__}: {exc}").split())[:120]
                print(f"[grounder] {spec} ERR target={target!r}: {detail}", file=sys.stderr, flush=True)
                raise
            finally:
                aclose = getattr(stream, "aclose", None)
                if callable(aclose):
                    with suppress(Exception):
                        await aclose()
        _record_tokens()
        if buf.strip():
            pt = _parse_pointer(buf)
            if pt is not None:
                return pt
        snippet = " ".join(redact(text).split())[:120]
        print(f"[grounder] {spec} MISS target={target!r} raw={snippet!r}", file=sys.stderr, flush=True)
        return None


AxQuery = Callable[[], Awaitable[list[dict] | None]]
AX_POLL_S = 0.25


class Resolver:
    """Tiers: AX fuzzy match (free, ms) -> a choice question over the numbered
    AX table (Decisions API, text only) -> pixel grounder on the frame."""

    def __init__(
        self,
        ax_query: AxQuery | None,
        grounder: ProviderGrounder | None,
        frame: Callable[[], Frame | None],
        chooser=None,
        max_choices: int = 40,
        *,
        elements: ElementStore | None = None,
    ):
        self.ax_query = ax_query
        self.elements = elements
        self.grounder = grounder
        self.frame = frame
        self.chooser = chooser  # a Decider; None disables the choice tier
        self.max_choices = max_choices
        self.stats = {"ax": 0, "ax_choice": 0, "grounder": 0, "miss": 0}

    def _found(
        self, c: dict, via: str, t0: float, score: float, *, ax_ms: float = 0.0, grounder_ms: float = 0.0
    ) -> Found:
        return Found(
            int(c["x"] + c["w"] / 2),
            int(c["y"] + c["h"] / 2),
            describe(c),
            via,
            (time.perf_counter() - t0) * 1000,
            score,
            c.get("role", ""),
            ax_ms=ax_ms,
            grounder_ms=grounder_ms,
        )

    async def _choose(self, target: str, cands: list[dict]) -> dict | None:
        from ..decide.base import Question

        usable = [c for c in cands if c.get("w", 0) > 0 and c.get("h", 0) > 0][: self.max_choices]
        if not usable:
            return None
        # Reading order, numbered, so "second" and "below X" are answerable.
        usable.sort(key=lambda c: (round(c.get("y", 0) / 8), c.get("x", 0)))
        options = [
            f"{i + 1}. {describe(c)}" + (f" = {c['value'][:40]!r}" if c.get("value") else "")
            for i, c in enumerate(usable)
        ]
        options.append("none of these")
        q = Question(
            name="target",
            kind="choice",
            instructions=f"Elements of the app on screen, in reading order (top to bottom). Which one does the user mean by: {target!r}?",
            options=options,
        )
        try:
            answers = await asyncio.wait_for(self.chooser.decide([q]), 6)
        except Exception:
            return None
        a = answers[0] if answers else None
        if a is None or not a.choice or a.choice == "none of these":
            return None
        p = (a.probabilities or {}).get(a.choice, a.confidence if a.confidence is not None else 1.0)
        if p is not None and p < 0.4:
            return None
        return usable[options.index(a.choice)] if a.choice in options else None

    def _frame_size(self) -> tuple[int, int] | None:
        f = self.frame()
        if f is not None and f.width > 0 and f.height > 0:
            return (f.width, f.height)
        return None

    async def _wait_for_retry(self, target: str, previous: ElementTable | None, delay: float) -> None:
        """A matching push wakes a fresh AX query; never act on the pushed coordinates."""
        if self.elements is None:
            await asyncio.sleep(delay)
            return
        try:
            async with asyncio.timeout(delay):
                while True:
                    previous = await self.elements.next_table(previous)
                    if match_ax(target, list(previous.elements.values()), frame_size=self._frame_size()):
                        return
        except TimeoutError:
            pass  # The table can be truncated or the client may not push one.

    async def find(self, target: str, *, wait_s: float = 1.5) -> Found | None:
        """AX first (retrying briefly: the element may be about to appear),
        then the grounder."""
        t0 = time.perf_counter()
        deadline = t0 + wait_s
        cands: list[dict] | None = None
        ax_ms = 0.0
        grounder_ms = 0.0
        t_ax0 = time.perf_counter()
        while self.ax_query is not None:
            # A table can arrive while the client is answering ax.query.
            previous = self.elements.latest if self.elements is not None else None
            cands = await self.ax_query()
            if cands is None:  # client cannot answer AX queries
                break
            m = match_ax(target, cands, frame_size=self._frame_size())
            if m:
                c, s = m
                ax_ms = (time.perf_counter() - t_ax0) * 1000
                self.stats["ax"] += 1
                found = self._found(c, "ax", t0, s, ax_ms=ax_ms, grounder_ms=0.0)
                print(
                    f"[resolve] {target!r} -> ({found.x}, {found.y}) via=ax ax={ax_ms:.0f}ms grounder=0ms",
                    file=sys.stderr,
                    flush=True,
                )
                return found
            remaining = deadline - time.perf_counter()
            if remaining <= 0:
                break
            await self._wait_for_retry(target, previous, min(AX_POLL_S, remaining))
        if self.ax_query is not None:
            ax_ms = (time.perf_counter() - t_ax0) * 1000
        if cands and self.chooser is not None:
            c = await self._choose(target, cands)
            if c is not None:
                self.stats["ax_choice"] += 1
                found = self._found(c, "ax+choice", t0, 0.8, ax_ms=ax_ms, grounder_ms=0.0)
                print(
                    f"[resolve] {target!r} -> ({found.x}, {found.y}) via=ax+choice ax={ax_ms:.0f}ms grounder=0ms",
                    file=sys.stderr,
                    flush=True,
                )
                return found
        frame = self.frame()
        spec = getattr(self.grounder, "spec", getattr(self.grounder, "name", ""))
        g_timeout = 15.0 if spec.startswith(("lmstudio:", "ollama:", "openai-compatible:")) else 7.0
        if self.grounder is not None and frame is not None:
            t_g0 = time.perf_counter()
            try:
                pt = await asyncio.wait_for(self.grounder.locate(target, frame), g_timeout)
            except Exception as exc:
                if isinstance(exc, TimeoutError):
                    spec = getattr(self.grounder, "spec", getattr(self.grounder, "name", "grounder"))
                    print(f"[grounder] {spec} ERR target={target!r}: TimeoutError", file=sys.stderr, flush=True)
                pt = None
            grounder_ms = (time.perf_counter() - t_g0) * 1000
            if pt:
                self.stats["grounder"] += 1
                found = Found(
                    pt[0],
                    pt[1],
                    target,
                    f"grounder:{self.grounder.name}",
                    (time.perf_counter() - t0) * 1000,
                    0.7,
                    ax_ms=ax_ms,
                    grounder_ms=grounder_ms,
                )
                print(
                    f"[resolve] {target!r} -> ({found.x}, {found.y}) via={found.via} ax={ax_ms:.0f}ms grounder={grounder_ms:.0f}ms",
                    file=sys.stderr,
                    flush=True,
                )
                return found
        self.stats["miss"] += 1
        print(
            f"[resolve] {target!r} -> MISS ax={ax_ms:.0f}ms grounder={grounder_ms:.0f}ms",
            file=sys.stderr,
            flush=True,
        )
        return None
