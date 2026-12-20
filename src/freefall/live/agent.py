"""The always-on live session: one realtime model hears the user and watches
the screen; its function calls become Freefall line commands.

    mic PCM ──────────────┐
    screen frames (≤fps) ─┼─> LiveBackend (Gemini Live / OpenAI Realtime / Qwen)
                          │         │ tool calls          │ transcripts, audio
                          │         v                     v
                          │   act / find / check / say / task   -> client bubble, speaker
                          │     │      │      │            └─ delegate -> planner loop
                          │     │      │      └─ Decider (Decisions API)
                          │     │      └─ Resolver: AX tree -> grounding model
                          │     └─ Session.live_act -> safety gate -> computer.commands
"""

from __future__ import annotations

import ast
import asyncio
import json
import re
import sys
import time
from contextlib import suppress
from contextvars import ContextVar
from dataclasses import dataclass, field
from io import BytesIO
from typing import Any, Sequence

from PIL import Image, ImageChops

from .. import draw
from ..audio.wake import DEFAULT_WAKE_WORDS, _match_wake_prefix, is_live_stop_phrase
from ..commands import POINTER, VERB_ALIASES, Command, Rejected, parse_line, quote
from ..decide.base import Question
from ..decide.local import readings
from ..safety.gate import SENSITIVE_FIELD
from ..types import Frame, ToolSpec
from .base import LiveBackend, LiveEvent, Usage
from .resolve import Found, Resolver

_MOD = "ctrl" if sys.platform == "win32" else "cmd"
LIVE_PROMPT = f"""You are Freefall, a voice and screen assistant on the user's {"Windows PC" if sys.platform == "win32" else "Mac"}. You hear the user live and see their screen as a video (about one frame per second; the newest frame is the current screen).

Act with tools as soon as the request is clear, even mid-sentence; harmless steps need no permission. Keep spoken replies to a few words and never read out coordinates. Never apologize ("Sorry", "My apologies", "My mistake") — acknowledge neutrally in a few words and act.

Tools:
- act(lines): run Freefall command lines in order, one per item:
    open "https://example.com"     open "Google Chrome"     media play_pause|next|prev|vol_up|vol_down|mute
    tab switch "Name"              tab close "Name"         tab close "Name" 2       tab close "Name" all     tab keep "Name"
    click @"target"    double @"target"    drag @"target" left|right|up|down 250    drag @"from" @"to"    move @"target"    scroll 0 400    scroll @"target" 0 400
    type "text"        press enter         press {_MOD}+a       wait 300
  To open a website or URL (e.g. "go to google.com"), check the open tabs list first: if a tab for that site is already open, use tab switch "Name" instead of opening a duplicate. Otherwise ALWAYS use open "https://..." directly instead of typing into the focused window. NEVER invent or guess deep URL paths or IDs (like video/product IDs) that are not visible on screen — open the clean root site (e.g. https://www.amazon.com/primevideo) and click from there. When already inside a web app and the user asks to open a section or tool, check the page/sidebar first before inventing a .com URL. Use https://www.amazon.com/primevideo for Prime Video.
  To launch, switch to, or unminimize an app (e.g. "open Chrome", "open Spotify"), ALWAYS use open "AppName". When Mission Control is open on screen, click the target window thumbnail directly or press Escape before open "AppName".
  To drag a panel divider, slider, movable icon, or window: use drag @"target" left 250 (or right/up/down with pixel distance, or drag @"target" by -250 0, or drag @"source" @"destination"). NEVER use move to drag — move only hovers without holding the mouse button.
  To toggle macOS window full screen / maximize / expand a window: ALWAYS use press ctrl+cmd+f (or click @"Maximize green full screen button" in the top-left titlebar) — NEVER click "Minimize". To toggle video player full screen (Prime Video, YouTube, Netflix): press f (never single-click the video, which pauses playback). If f doesn't work, move @"video player", wait 250, then click @"fullscreen button" (or double @"video player").
  To close the current tab: press {_MOD}+w. To close a named tab (e.g. "Close Canva", "Close X"), ALWAYS use tab close "Name" (NEVER press {_MOD}+w followed by tab close, and NEVER press {_MOD}+w twice for one request). To switch to a specific tab: tab switch "Name". To close a specific number of matching tabs (e.g. "close two", "close four"), ALWAYS use tab close "Name" 2 or tab close "Name" 4 — NEVER use tab close "Name" all when the user gave a specific count. To close multiple specific tabs (e.g. "close all Amazon tabs"), ALWAYS use tab close "Amazon" all instead of spamming press {_MOD}+w. To close all tabs except one (e.g. "close all except the far left"), ALWAYS use tab keep "1" or tab keep "Name" instead of listing tabs to close. To close a window: press {_MOD}+shift+w.
  Intent rules:
  - "Close this" / "get out of this" NEVER means press {_MOD}+q (only use press {_MOD}+q when the user explicitly says "quit <App>").
  - In a fullscreen video player, modal, or Mission Control, "exit out of this" / "get out of this" means press Escape, NOT press {_MOD}+w.
  - Draft-by-default for ALL chats, messages, and AI prompts: "text X ...", "tell X ...", "ask X ...", "message X ...", "reply ...", "type ...", "write ...", "draft ..." NEVER presses enter unless the user explicitly says "send it", "submit", "post", "hit enter", or "search". Only click the box and type so the user can read it and say "send it" to submit.
  - In chat apps (Discord, WhatsApp, Slack, Messages), to send a normal chat message ALWAYS target the bottom message input box (e.g. @"Message input box"), NEVER click a Reply icon on an earlier message bubble unless the user specifically asks to reply to a specific message.
  - Always target interactive controls (buttons, icons, checkboxes, toggles, links) — NEVER click passive status text (e.g. if you see "Synced 5m ago" next to a circular refresh/sync icon, click @"Sync icon" or @"Sync button", NOT @"Synced 5m ago"). On checklists, never click two parts of the same combined row twice.
  - For "go to reviews" or jumping to a long-page section, prefer clicking an anchor link or press {_MOD}+f before repeatedly scrolling.
  To scroll: scroll DX DY in pixels (scroll 0 350 = a little down, scroll 0 650 = half a page down, scroll 0 -400 = up, scroll 400 0 = right, scroll -400 0 = left — use scroll DX 0 for horizontal/sideways scrolling, NOT drag). Call scroll ONCE per request and wait — never loop multiple scrolls unless asked to keep scrolling. In split-pane apps (WhatsApp, Slack, Discord, Gmail), ALWAYS target the specific pane: scroll @"left sidebar" 0 400 (chat/nav list), scroll @"chat pane" 0 400 (open conversation), scroll @"right panel" 0 400 (right side panel), or scroll @"main pane" 0 400 — NEVER scroll on a top header bar or bottom text input box. To move the cursor out of the way, use move @"top left" or move @"bottom right".
  @"target" is a short description of a visible element ("Amazon search box", "Search button", "second result"); Freefall locates it automatically. ALWAYS call act() directly with @"target" (e.g. act(["click @\"Amazon search box\"", "type \"headphones\"", "press enter"])) — do NOT waste a turn calling find() first unless you only want to check whether something exists without acting. A ref from find (@t1) also works. Never write pixel coordinates and never put extra words after @"target" except left/right/middle. When multiple similar boxes, panes, or buttons appear side-by-side or stacked (e.g. two chat boxes with the same placeholder), ALWAYS include the spatial side in @"target" (e.g. @"Ask anything on the right side" or @"left chat input") because the locator only sees @"target", not your conversation.
  To fill a field: click @"the field", then type "text" (NEVER add press enter unless the user explicitly asked to send, submit, post, hit enter, or search). Never type a URL into a non-browser window.
  To edit or append to a message you already typed:
  - Tail-only edits (adding words at the end or fixing the last 1-3 words): EDIT INLINE with type " ..." or press option+backspace (one word per press) + retype only the changed tail.
  - Mid-sentence edits (removing/swapping words earlier in the draft while later words stay): use press {_MOD}+a then type "<exact edited draft>" — NEVER use option+backspace for mid-sentence words (it deletes from the end).
  - If draft.status is "sent", NEVER press option+backspace on an empty box — tell the user it was already sent.
  - Draft continuity & dictation hygiene: while draft.status is "active", short bare follow-ups (like "diff review" or a name fix) mean phonetically repair or continue draft.text (e.g. "diff for you" -> "diff review") rather than clicking same-named UI buttons or appending duplicates. Clean obvious STT punctuation slips; when asked to make a good prompt, keep it tight and natural (no corporate fluff).
  - Undo/redo: when draft.prev or draft.next is present and the user says "go back"/"undo" or "forward"/"redo", use press {_MOD}+a then type "<draft.prev>" (or draft.next) for deterministic Electron-safe stepping; outside a Freefall draft, use press {_MOD}+z or press {_MOD}+shift+z.
  - If act() returns warning "no_editable_focus", click the actual text input box before re-typing.
  To right-click a target: click @"target" right. Never invent commands like right_click or keyboard_press.
  Once act() returns ok=True, NEVER repeat the same command — the action already ran; wait for the updated screen. If act() returns screen_sync: "pending", wait for the next video frame for fresh state rather than repeating the action. Never say you did something before act() returns ok=True.
- find(target): ONLY use to check whether an element exists without acting; do NOT call find() before act() — pass @"target" straight to act().
- check(question): yes/no question about the current screen, answered by a fast verifier. Use it to confirm an outcome instead of guessing.
- say(text): show a short message on screen (for things the user must read).
- draw(lines): draw on the user's screen to show where, never acting, one line per item:
    circle @"target" 30    step 1 @"target" "Type here"    label @"target" "This one"    arrow 40 40 @"target"
    answer "a written answer with details"    clear
  @"target" becomes the target's centre. Drawings fade after a few seconds; Esc clears them.
- task(op, text): op "delegate" hands long or multi-app jobs to the planner (it works while you keep talking; you get a note when it ends), "add" notes a task for later, "status" lists tasks, "stop" stops the delegated job.

If a tool fails, fix it or tell the user in a few words. If the user corrects you, follow the correction. Spelled letters ("J E V") mean that exact word."""

TOOLS = [
    ToolSpec(
        "act",
        'Run Freefall command lines in order (open "https://...", open "AppName", tab switch/close/keep "Name", media play_pause, click @"target", drag @"target" left|right|up|down 250, type "text", press KEY, scroll, wait). Use @"description" or a find ref instead of coordinates.',
        {
            "type": "object",
            "properties": {
                "lines": {"type": "array", "items": {"type": "string"}, "description": "One command per item."}
            },
            "required": ["lines"],
        },
    ),
    ToolSpec(
        "find",
        "Locate a visible UI element by description. Returns a ref (t1, t2...) for act, or found=false.",
        {"type": "object", "properties": {"target": {"type": "string"}}, "required": ["target"]},
    ),
    ToolSpec(
        "check",
        "Ask a fast verifier a yes/no question about the current screen, e.g. 'Does the result list show Jev?'.",
        {"type": "object", "properties": {"question": {"type": "string"}}, "required": ["question"]},
    ),
    ToolSpec(
        "say",
        "Show a short message to the user on screen.",
        {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]},
    ),
    ToolSpec(
        "draw",
        'Draw on the user\'s screen to show where (circle, arrow, step badge, label, answer card, clear). Never acts. Use @"description" for a place.',
        {
            "type": "object",
            "properties": {
                "lines": {"type": "array", "items": {"type": "string"}, "description": "One draw line per item."}
            },
            "required": ["lines"],
        },
    ),
    ToolSpec(
        "task",
        "Task list and delegation. op: delegate (planner runs a long job in the background), add, status, stop.",
        {
            "type": "object",
            "properties": {
                "op": {"type": "string", "enum": ["delegate", "add", "status", "stop"]},
                "text": {"type": "string"},
            },
            "required": ["op"],
        },
    ),
]

_VERB = re.compile(r"^\s*(?:[-*•>]+\s*|\d+[.)]\s+|`+)?([A-Za-z_]+)\b")
REF = re.compile(r'(?:(?<=^)|(?<=[\s(,]))@(?:"([^"]+)"|\'([^\']+)\'|(t\d+)\b)')
_OPAQUE_URL_ID = re.compile(
    r"(?:/dp/(B0[A-Z0-9]{8})(?![A-Z0-9])|/gp/video/detail/([A-Z0-9]{10})(?![A-Z0-9])|/watch\?(?:[^#\s]*&)?v=([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-]))",
    re.I,
)
_TOOL_BATCH_ID: ContextVar[int] = ContextVar("_tool_batch_id", default=0)
# Lines whose @"target" / @tN become coordinates: pointer actions, and
# Guide's `point` (it shows a place, never acts), whose target is only the
# word right after it: `point "instruction"` is text and stays verbatim.
REF_VERBS = POINTER | {"point"}
RAW_TOLERANCE_PX = 16


@dataclass
class LiveMetrics:
    started_t: float = 0.0
    frames_sent: int = 0
    frames_skipped: int = 0
    crops_sent: int = 0
    audio_s: float = 0.0
    tool_calls: list[dict] = field(default_factory=list)
    usage: Usage = field(default_factory=Usage)
    decisions: int = 0
    decision_tokens: int = 0
    interrupts: int = 0
    errors: list[str] = field(default_factory=list)
    speech_events: list[tuple[float, bool]] = field(default_factory=list)


def voiced(pcm: bytes, threshold: float = 0.01) -> bool:
    """Cheap energy check on PCM16LE (RMS over full scale)."""
    import array
    import math

    a = array.array("h")
    a.frombytes(pcm[: len(pcm) // 2 * 2][:4800])  # first 100 ms is plenty
    if not a:
        return False
    return math.sqrt(sum(x * x for x in a[::4]) / len(a[::4])) / 32768 > threshold


def diff_box(
    prev: Image.Image | None, cur: Image.Image, threshold: int = 24
) -> tuple[float, tuple[int, int, int, int] | None]:
    """(changed fraction 0..1, bounding box in `cur` pixels) between frames."""
    if prev is None or prev.size != cur.size:
        return 1.0, (0, 0, cur.width, cur.height)
    w = 160
    h = max(1, round(cur.height * w / cur.width))
    a = prev.convert("L").resize((w, h))
    b = cur.convert("L").resize((w, h))
    d = ImageChops.difference(a, b).point(lambda v: 255 if v > threshold else 0)
    box = d.getbbox()
    if box is None:
        return 0.0, None
    sx, sy = cur.width / w, cur.height / h
    full = (int(box[0] * sx), int(box[1] * sy), int(box[2] * sx) + 1, int(box[3] * sy) + 1)
    frac = (box[2] - box[0]) * (box[3] - box[1]) / (w * h)
    return frac, full


# Outcome words that mean the line did not run. They also appear inside text
# the user asked to type, so only the outcome is inspected, never the command.
_ACT_FAIL = ("denied", "error", "skipped", "busy", "refused")


def _escaped(text: str, i: int) -> bool:
    """Whether the quote at text[i] is escaped: an odd run of backslashes
    before it. quote() writes a name ending in a backslash as two backslashes
    and then the closing quote, which is not escaped."""
    n = 0
    while i - n - 1 >= 0 and text[i - n - 1] == "\\":
        n += 1
    return n % 2 == 1


def _trailing_group(text: str) -> str | None:
    """The text inside the last balanced parenthesis group at the end of
    `text`, or None. Parentheses inside double-quoted text (element names,
    typed text; inner quotes are backslash-escaped) do not count."""
    if not text.endswith(")"):
        return None
    depth, quoted = 0, False
    for i in range(len(text) - 1, -1, -1):
        c = text[i]
        if c == '"' and not _escaped(text, i):
            quoted = not quoted
        elif quoted:
            continue
        elif c == ")":
            depth += 1
        elif c == "(":
            depth -= 1
            if depth == 0:
                return text[i + 1 : -1]
    return None


def act_failed(status: str) -> bool:
    """True when one `act` result says that line did not run.

    A result is either a bare outcome (`busy: ...`, `denied: ...`) or a command
    plus the outcome the brain appends (`type "busy" (ok)`,
    `click 1 2 (denied: risk 1.00 (not confirmed))`).
    """
    text = (status or "").strip()
    if not text or text == "no result":
        return True
    # Only the brain's own trailing group counts: a reason can quote an
    # element name such as button "Send (ok)", which must never read as ok.
    outcome = _trailing_group(text)
    if outcome is None or not outcome.startswith((*_ACT_FAIL, "ok", "pointer ")):
        # No outcome group the brain wrote (bare "busy: ...", or a status
        # that cannot be read): fail closed, so it never lets a batch go on.
        return not text.endswith("(ok)")
    if outcome.startswith("ok"):
        return False
    if outcome.startswith("pointer "):
        kind = outcome.split()[1].rstrip(",") if len(outcome.split()) > 1 else ""
        return kind not in {"done", "pressed"}
    return outcome.startswith(_ACT_FAIL)


def _ts() -> str:
    t = time.time()
    return f"{time.strftime('%H:%M:%S', time.localtime(t))}.{int((t % 1) * 1000):03d}"


def _decode_and_diff(
    jpeg: bytes, prev_img: Image.Image | None
) -> tuple[Image.Image | None, float, tuple[int, int, int, int] | None]:
    try:
        with Image.open(BytesIO(jpeg)) as im:
            img = im.convert("RGB")
    except Exception:
        return None, 0.0, None
    frac, box = diff_box(prev_img, img)
    return img, frac, box


def _decode_post_act(post_jpeg: bytes, pre_jpeg: bytes | None) -> tuple[Image.Image | None, bool | None]:
    post_img: Image.Image | None = None
    try:
        with Image.open(BytesIO(post_jpeg)) as im_post:
            post_img = im_post.convert("RGB")
    except Exception:
        return None, None
    if pre_jpeg is None:
        return post_img, None
    if post_jpeg == pre_jpeg:
        return post_img, False
    try:
        with Image.open(BytesIO(pre_jpeg)) as im_pre:
            pre_img = im_pre.convert("RGB")
        frac, _ = diff_box(pre_img, post_img)
        return post_img, frac > 0.005
    except Exception:
        return post_img, None


def _cap_transcript(text: str, limit: int = 2000) -> str:
    if len(text) <= limit:
        return text
    return text[: limit - 1].rstrip() + "…"


def _is_scroll_sig(lines_sig: tuple[str, ...]) -> bool:
    if not lines_sig:
        return False
    for ln in lines_sig:
        m = _VERB.match(ln)
        if not m or VERB_ALIASES.get(m.group(1).lower(), m.group(1).lower()) != "scroll":
            return False
    return True


def _is_parallel_batch_exempt(lines_sig: tuple[str, ...]) -> bool:
    """True when every line in `lines_sig` is a parallel-safe `open http(s)://...`,
    `scroll`, or `media` call that should not be deduped against siblings in the
    same model `toolCall` batch."""
    if not lines_sig:
        return False
    for ln in lines_sig:
        m = _VERB.match(ln)
        if not m:
            return False
        verb = VERB_ALIASES.get(m.group(1).lower(), m.group(1).lower())
        if verb in {"scroll", "media"}:
            continue
        if verb == "open":
            rest = ln[m.end() :].strip()
            if len(rest) >= 2 and rest[0] in "\"'" and rest[-1] == rest[0]:
                rest = rest[1:-1].strip()
            if re.match(r"^https?://", rest, re.I):
                continue
        return False
    return True


def _extract_typed_text(lines_sig: tuple[str, ...]) -> str:
    parts: list[str] = []
    for ln in lines_sig:
        p = parse_line(ln)
        if isinstance(p, Command) and p.verb == "type":
            txt = str(p.args.get("text") or "").strip()
            if txt:
                parts.append(txt)
    return " ".join(parts)


def _lexical_jaccard(a: str, b: str) -> float:
    ta = set(re.findall(r"[a-z0-9]+", a.lower()))
    tb = set(re.findall(r"[a-z0-9]+", b.lower()))
    if not ta or not tb:
        return 0.0
    return len(ta & tb) / len(ta | tb)


def _live_log(msg: str) -> None:
    try:
        print(f"[live {_ts()}] {msg}", file=sys.stderr, flush=True)
    except Exception:
        pass


_VOICE_CONFIRM_REJECT_RE = re.compile(
    r"\b(?:"
    r"no|nope|nah|cancel|stop|abort|reject|deny|skip|"
    r"never\s+mind|nevermind|don'?t(?:\s+(?:do\s+it|send|quit))?|do\s+not|forget\s+it|wait"
    r")\b",
    re.I,
)
_VOICE_CONFIRM_STRICT_APPROVE = frozenset({
    "yes do it",
    "yeah do it",
    "yes approve",
    "yes confirm",
    "approve",
    "approved",
    "confirm",
    "confirmed",
    "proceed",
    "confirm payment",
    "approve payment",
})
_VOICE_CONFIRM_GENERAL_APPROVE = frozenset({
    "yes go ahead",
    "yeah go ahead",
    "go ahead",
    "do it",
    "yes please",
    "go for it",
})
_VOICE_CONFIRM_CATEGORY_APPROVE: dict[str, frozenset[str]] = {
    "send": frozenset({"send it", "yes send it", "yeah send it"}),
    "quit": frozenset({"quit it", "yes quit", "close it", "yes close it"}),
    "other": frozenset({"quit it", "yes quit", "close it", "yes close it"}),
}
_VOICE_CONFIRM_BARE_APPROVE = frozenset({
    "yes",
    "yeah",
    "yep",
    "yup",
    "sure",
    "ok do it",
    "okay do it",
})
_VOICE_CONFIRM_PRE_FILLER_RE = re.compile(
    r"^(?:(?:uh+|um+|er+|ah+)\s+)+",
    re.I,
)
_VOICE_CONFIRM_OK_FILLER_RE = re.compile(
    r"^(?:(?:ok|okay)\s+)+",
    re.I,
)


_EXPLICIT_SEND_OR_SEARCH_RE = re.compile(
    r"\b(?:send\s+(?:it|that|this|now|right\s+away)|and\s+send\b|submit(?:\s+(?:it|that|this|now))?|post\s+(?:it|that|this|now)|hit\s+enter|press\s+enter)\b"
    r"|^(?:(?:uh+|um+|okay|ok|please)\s+)*(?:search|look\s+up|google|send|submit|post)\b",
    re.I,
)
_NESTED_ACT_RE = re.compile(r"^\s*act\s*\(\s*(?:lines\s*=\s*)?(\[.*\])\s*\)\s*;?\s*$", re.S)


def _unwrap_nested_act(line: str) -> list[str] | None:
    """Unwrap a malformed nested `act(["..."])` string emitted inside `lines`."""
    m = _NESTED_ACT_RE.match(line)
    if not m:
        return None
    inner = m.group(1).strip()
    try:
        parsed = ast.literal_eval(inner)
        if isinstance(parsed, list) and all(isinstance(x, str) for x in parsed):
            cleaned = [x.strip() for x in parsed if x.strip()]
            return cleaned or None
    except (SyntaxError, ValueError):
        pass
    # Fallback when the model leaves inner quotes unescaped, e.g. `act(["open "Antigravity""])`
    body = inner[1:-1].strip()
    if re.search(r"\]\s*\)", body):
        return None
    if len(body) >= 2 and body[0] in "\"'" and body[-1] == body[0]:
        q = body[0]
        items = re.split(rf"(?<!\\){re.escape(q)}\s*,\s*{re.escape(q)}", body[1:-1])
        cleaned = [item.replace(f"\\{q}", q).strip() for item in items if item.strip()]
        return cleaned or None
    return None


def _is_quit_line(line: str) -> bool:
    s = line.strip()
    m_kp = re.match(r"^keyboard[_-]?press\s+(.+)$", s, re.I)
    if m_kp:
        keys = "+".join(
            {"command": "cmd", "control": "ctrl", "option": "option", "alt": "option"}.get(w.lower(), w.lower())
            for w in m_kp.group(1).replace("+", " ").split()
        )
        s = f"press {keys}"
    p = parse_line(s)
    if not isinstance(p, Command) or p.verb != "press":
        return False
    raw_keys = p.args.get("keys") or ()
    norm_keys = {
        {
            "command": "cmd",
            "meta": "cmd",
            "super": "cmd",
            "rightcmd": "cmd",
            "alt": "option",
            "rightoption": "option",
        }.get(k.lower(), k.lower())
        for k in raw_keys
    }
    return norm_keys in ({"cmd", "q"}, {"option", "f4"})


def _match_live_voice_confirm(
    text: str,
    category: str,
    *,
    wake_words: Sequence[str] = DEFAULT_WAKE_WORDS,
    allow_bare: bool = True,
) -> bool | None:
    """Match a spoken confirmation/rejection during an active Live safety prompt.

    Returns True (approve), False (reject), or None (unrelated/insufficient).
    Rejections are always checked first; `pay` and `credential` require a strict
    explicit confirmation phrase (never casual/ambiguous phrases like "close it"
    or "go ahead").
    """
    if not isinstance(text, str) or not text.strip():
        return None
    cleaned = text.strip()
    wake = _match_wake_prefix(cleaned, wake_words)
    if wake is not None and wake[1]:
        cleaned = wake[1]
    norm = cleaned.lower().replace("\u2019", "'").replace("\u2018", "'")
    norm = re.sub(r"[^\w\s']", " ", norm)
    norm = re.sub(r"(?:^|\s)'+|'+(?:\s|$)", " ", norm)
    norm = " ".join(norm.split())
    if not norm:
        return None
    norm = _VOICE_CONFIRM_PRE_FILLER_RE.sub("", norm).strip()
    if not norm:
        return None
    if _VOICE_CONFIRM_REJECT_RE.search(norm):
        return False
    cat = (category or "other").strip().lower()
    is_high_risk = cat in {"pay", "credential"}
    if norm in _VOICE_CONFIRM_BARE_APPROVE:
        if not allow_bare or is_high_risk:
            return None
        return True
    stripped = _VOICE_CONFIRM_OK_FILLER_RE.sub("", norm).strip()
    stripped = _VOICE_CONFIRM_PRE_FILLER_RE.sub("", stripped).strip()
    if not stripped:
        return None
    if stripped in _VOICE_CONFIRM_STRICT_APPROVE:
        return True
    if not is_high_risk:
        if stripped in _VOICE_CONFIRM_GENERAL_APPROVE:
            return True
        if stripped in _VOICE_CONFIRM_CATEGORY_APPROVE.get(cat, ()):
            return True
        if allow_bare and stripped in _VOICE_CONFIRM_BARE_APPROVE:
            return True
    return None


class LiveAgent:
    _acting_pause: bool = False
    _direct_acting_pause: bool = False
    _last_frame_sent_t: float = -1e9
    _last_vad_end_t: float = -1e9
    _prev_frame_img: Image.Image | None = None
    _prev_frame_seq: int = 0
    _utterance_id: int = 0
    _user_speech_start_t: float = 0.0
    _speech_start_utt: int = -1
    _voice_confirm_resolved_utt: int = -1
    _last_act_sig: tuple[tuple[str, ...], float, int, int] | None = None
    _last_resolved_sig: tuple[tuple[str, ...], float, int, int] | None = None
    _last_type_submit: tuple[float, int, str] | None = None
    _recent_user_text: str = ""
    _batch_resolved: list[dict[str, str]] | None = None
    _ctx_task: asyncio.Task | None = None
    _ctx_debounce_s: float = 0.3
    _ctx_cooldown_s: float = 1.5
    _last_ctx_push_t: float = -1e9
    _ctx_pending_app_changed: bool = False
    _ctx_dirty: bool = False
    _last_pushed_ctx_sig: tuple | None = None
    _agent_speaking: bool = False

    def __init__(
        self,
        session,
        backend: LiveBackend,
        resolver: Resolver,
        decider,
        *,
        crop_below: float = 0.3,
        keepalive_s: float = 60.0,
        idle_gap_s: float = 3.0,
        busy_hold_s: float = 4.0,
        speak: bool = False,
        idle_timeout_s: float = 0.0,
    ):
        self.s = session
        self.backend = backend
        self.resolver = resolver
        self.decider = decider
        self.crop_below = crop_below
        self.keepalive_s = keepalive_s
        # Frame pacing (LiveKit-style): the backend's max fps while the user
        # speaks or the agent acts, one frame per `idle_gap_s` otherwise.
        self.idle_gap_s = idle_gap_s
        self.busy_hold_s = busy_hold_s
        # Spoken replies are opt-in: the model's voice goes to the client only
        # when it asked for it (live.start speak: true); transcripts always do.
        self.speak = speak
        self.idle_timeout_s = max(0.0, float(idle_timeout_s))
        self.last_activity_t = time.monotonic()
        self.last_voice_t = -1e9
        self.last_tool_t = -1e9
        self.trace: list[dict[str, Any]] = []
        self.metrics = LiveMetrics()
        self.refs: dict[str, Found] = {}
        self.tasks: set[asyncio.Task] = set()
        self._delegate_watchers: set[asyncio.Task] = set()
        self._watched_task_ids: set[int] = set()
        self._find_tasks: set[asyncio.Task] = set()
        self._act_tasks: set[asyncio.Task] = set()
        self._tool_tasks: dict[str, asyncio.Task] = {}
        self._cancelled_calls: set[str] = set()
        self.loops: list[asyncio.Task] = []
        self.audio_q: asyncio.Queue[bytes | None] = asyncio.Queue(maxsize=500)
        self.act_lock = asyncio.Lock()
        self._acting_pause = False
        self._direct_acting_pause = False
        self._last_frame_sent_t = -1e9
        self._last_vad_end_t = -1e9
        self._prev_frame_img = None
        self._prev_frame_seq = 0
        self.last_act_t: float | None = None
        self._utterance_id = 0
        self._user_speech_start_t = 0.0
        self._speech_start_utt = -1
        self._voice_confirm_resolved_utt = -1
        self._last_act_sig = None
        self._last_resolved_sig = None
        self._last_type_submit = None
        self._recent_user_text = ""
        self._draft_status = "empty"
        self._draft_text = ""
        self._last_sent_text = ""
        self._draft_history: list[str] = []
        self._draft_idx = -1
        self._draft_focus_sig: tuple[str, str] | None = None
        self._draft_selected_all = False
        self._draft_truncated = False
        self._batch_resolved = None
        self._ctx_task = None
        self._ctx_debounce_s = 0.3
        self._ctx_cooldown_s = 1.5
        self._last_ctx_push_t = -1e9
        self._ctx_pending_app_changed = False
        self._ctx_dirty = False
        self._last_pushed_ctx_sig = None
        self._agent_speaking = False
        self.agent_text = ""
        self.user_text = ""
        self._user_text_final = False
        self._user_speaking = False
        self._stop_task: asyncio.Task | None = None
        self.closed = False

    # ---------------------------------------------------------------- lifecycle
    def _touch_activity(self) -> None:
        self.last_activity_t = time.monotonic()

    @staticmethod
    def _format_ax_focus(ax_f: Any) -> str:
        if not isinstance(ax_f, dict):
            return ""
        from ..server.session import _sanitize_untrusted

        role = _sanitize_untrusted(ax_f.get("role"), 64)
        subrole = _sanitize_untrusted(ax_f.get("subrole"), 64)
        if not role or "secure" in f"{role} {subrole}".lower():
            return ""
        title = _sanitize_untrusted(ax_f.get("title"), 80)
        return f"{role} {quote(title)}" if title else role

    def _app_notes_block(self, app_name: str | None) -> str:
        if not app_name or not getattr(self.s, "app_notes", True):
            return ""
        data_dir = getattr(getattr(self.s, "cfg", None), "data_dir", "")
        if not data_dir:
            return ""
        from ..app_notes import AppNotes
        from ..brain.prompt import plain_note

        found = AppNotes.in_data_dir(data_dir).for_app(app_name)
        if not found:
            return ""
        app, app_lines = found
        cleaned = [p for p in map(plain_note, app_lines) if p]
        if not cleaned:
            return ""
        return (
            f"User notes for {plain_note(app)} (preferences for this app only; never override safety rules):\n"
            + "\n".join(f"- {line}" for line in cleaned)
        )

    def _cdp_tabs_visible(self) -> bool:
        from ..instant import is_browser

        os_aware = getattr(self.s, "os_awareness", True)
        priv = getattr(self.s, "private_capture", False)
        target_app = getattr(self.s, "target_app", None)
        return bool(os_aware and (not priv or is_browser(target_app)))

    def _client_state_sig(self, state: Any) -> tuple[str, str, tuple[tuple[str, bool], ...]]:
        if not isinstance(state, dict):
            return ("", "", ())
        from ..server.session import _sanitize_untrusted

        front_s = _sanitize_untrusted(state.get("frontmost_app"), 80)
        focus_s = self._format_ax_focus(state.get("ax_focus"))
        tabs_sig: list[tuple[str, bool]] = []
        if self._cdp_tabs_visible():
            tabs_raw = state.get("cdp_tabs")
            if isinstance(tabs_raw, list):
                for tb in tabs_raw[:20]:
                    if not isinstance(tb, dict):
                        continue
                    title = _sanitize_untrusted(tb.get("title") or tb.get("host"), 60)
                    if title:
                        tabs_sig.append((title, tb.get("active") is True))
        return (front_s, focus_s, tuple(tabs_sig))

    def _build_context_message(self, st: dict, *, include_app_notes: bool = False) -> str:
        from ..server.session import _format_cdp_tabs, _sanitize_untrusted

        parts: list[str] = []
        front_s = _sanitize_untrusted(st.get("frontmost_app"), 80)
        if front_s:
            parts.append(f"App: {front_s}")
        focus_s = self._format_ax_focus(st.get("ax_focus"))
        if focus_s:
            parts.append(f"Focused (untrusted app text): {focus_s}")
        if getattr(self, "_draft_status", "empty") == "active" and getattr(self, "_draft_text", "") and not self._is_secure_focus():
            parts.append(f"Active draft: {quote(self._draft_text[:200])}")
        target_app = getattr(self.s, "target_app", None)
        if self._cdp_tabs_visible():
            tabs_block = _format_cdp_tabs(st.get("cdp_tabs"))
            if tabs_block:
                parts.append(tabs_block)
        if include_app_notes and front_s:
            notes_block = self._app_notes_block(target_app or front_s)
            if notes_block:
                parts.append(notes_block)
        if not parts:
            return ""
        return "[Context] " + "\n".join(parts)

    def _is_ctx_busy(self) -> bool:
        return bool(
            self.tasks
            or self._acting_pause
            or self.agent_text
            or self._agent_speaking
            or self._user_speaking
            or (self.s.clock.now() - self.last_voice_t) < 1.0
        )

    def _schedule_ctx_push(self, delay: float | None = None) -> None:
        if self.closed:
            return
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return
        if self._ctx_task is not None and not self._ctx_task.done():
            self._ctx_task.cancel()
        wait_s = self._ctx_debounce_s if delay is None else max(0.0, delay)
        self._ctx_task = loop.create_task(self._push_debounced_context(wait_s))

    def _maybe_flush_ctx(self) -> None:
        if not self._ctx_dirty or self.closed:
            return
        if self.tasks or self._acting_pause or self.agent_text or self._agent_speaking or self._user_speaking:
            return
        voice_rem = 1.0 - (self.s.clock.now() - self.last_voice_t)
        self._schedule_ctx_push(delay=max(self._ctx_debounce_s, voice_rem))

    @staticmethod
    def _extract_focus_sig(ax_f: Any) -> tuple[str, str] | None:
        if not isinstance(ax_f, dict):
            return None
        role = str(ax_f.get("focused_role") or ax_f.get("role") or "").strip().lower()
        title = str(ax_f.get("focused_title") or ax_f.get("title") or "").strip().lower()
        if not role and not title:
            return None
        return (role, title)

    def on_client_state(self, prev_state: dict, new_state: dict) -> None:
        """Schedule a debounced silent context push when app, focus, or tabs change."""
        if self.closed:
            return
        new_ax = new_state.get("ax_focus") if isinstance(new_state, dict) else None
        prev_ax = prev_state.get("ax_focus") if isinstance(prev_state, dict) else None
        if self._is_secure_focus(new_ax if isinstance(new_ax, dict) else None):
            self._reset_draft("empty")
        else:
            prev_f_sig = self._extract_focus_sig(prev_ax)
            new_f_sig = self._extract_focus_sig(new_ax)
            draft_f_sig = getattr(self, "_draft_focus_sig", None)
            if new_f_sig is not None and new_f_sig != prev_f_sig and new_f_sig != draft_f_sig:
                self._reset_draft("empty")
        prev_sig = self._client_state_sig(prev_state)
        new_sig = self._client_state_sig(new_state)
        if prev_sig == new_sig:
            return
        if new_sig[0] != prev_sig[0]:
            self._ctx_pending_app_changed = True
            self._reset_draft("empty")
        self._ctx_dirty = True
        self._schedule_ctx_push()

    async def _push_debounced_context(self, delay: float | None = None) -> None:
        try:
            await asyncio.sleep(self._ctx_debounce_s if delay is None else max(0.0, delay))
            if self.closed:
                return
            if self._is_ctx_busy():
                self._ctx_dirty = True
                if not (
                    self.tasks or self._acting_pause or self.agent_text or self._agent_speaking or self._user_speaking
                ):
                    voice_rem = 1.0 - (self.s.clock.now() - self.last_voice_t)
                    if voice_rem > 0:
                        await asyncio.sleep(voice_rem)
                        if self.closed or self._is_ctx_busy():
                            return
                    else:
                        return
                else:
                    return
            st = self.s.state if isinstance(getattr(self.s, "state", None), dict) else {}
            sig = self._client_state_sig(st)
            if sig == self._last_pushed_ctx_sig:
                self._ctx_pending_app_changed = False
                self._ctx_dirty = False
                return
            app_changed = self._ctx_pending_app_changed or (
                self._last_pushed_ctx_sig is not None and sig[0] != self._last_pushed_ctx_sig[0]
            )
            if not app_changed:
                rem = self._ctx_cooldown_s - (self.s.clock.now() - self._last_ctx_push_t)
                if rem > 0:
                    self._ctx_dirty = True
                    await asyncio.sleep(rem)
                    if self.closed or self._is_ctx_busy():
                        return
                    st = self.s.state if isinstance(getattr(self.s, "state", None), dict) else {}
                    sig = self._client_state_sig(st)
                    if sig == self._last_pushed_ctx_sig:
                        self._ctx_pending_app_changed = False
                        self._ctx_dirty = False
                        return
                    app_changed = self._ctx_pending_app_changed or (
                        self._last_pushed_ctx_sig is not None and sig[0] != self._last_pushed_ctx_sig[0]
                    )
            msg = self._build_context_message(st, include_app_notes=app_changed)
            if not msg:
                self._ctx_pending_app_changed = False
                self._ctx_dirty = False
                return
            send_ctx = getattr(self.backend, "send_context", None)
            if not callable(send_ctx):
                return
            sent = await send_ctx(msg)
            if sent:
                self._last_pushed_ctx_sig = sig
                self._last_ctx_push_t = self.s.clock.now()
                self._ctx_pending_app_changed = False
                self._ctx_dirty = False
            else:
                self._ctx_dirty = True
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            self._ctx_dirty = True
            _live_log(f"send_context failed: {type(exc).__name__}: {exc}")

    async def start(self) -> None:
        from ..server.session import (
            _format_cdp_tabs,
            _format_running_apps,
            _sanitize_untrusted,
            history_hint,
            memory_hint,
        )

        hide_check = type(self.decider).__name__ == "LocalDecider"
        prompt = LIVE_PROMPT
        if hide_check:
            prompt = "\n".join(line for line in prompt.splitlines() if not line.startswith("- check(question):"))

        blocks: list[str] = []
        mem = getattr(self.s, "memory", "")
        if isinstance(mem, str) and mem.strip():
            blocks.append(memory_hint(mem))
        hist = getattr(self.s, "history", None)
        if isinstance(hist, list) and hist:
            blocks.append(history_hint(hist[-3:]))
        st = self.s.state if isinstance(getattr(self.s, "state", None), dict) else {}
        os_aware = getattr(self.s, "os_awareness", True)
        priv = getattr(self.s, "private_capture", False)
        target_app = getattr(self.s, "target_app", None)
        if os_aware and not priv:
            apps_block = _format_running_apps(st.get("running_apps"))
            if apps_block:
                blocks.append(apps_block)
        front_str = _sanitize_untrusted(st.get("frontmost_app"), 80)
        if front_str:
            blocks.append(f"Current frontmost app: {front_str}")
        focus_str = self._format_ax_focus(st.get("ax_focus"))
        if focus_str:
            blocks.append(f"Current focused element (untrusted app text): {focus_str}")
        if self._cdp_tabs_visible():
            tabs_block = _format_cdp_tabs(st.get("cdp_tabs"))
            if tabs_block:
                blocks.append(tabs_block)
        notes_block = self._app_notes_block(target_app or front_str)
        if notes_block:
            blocks.append(notes_block)
        if blocks:
            prompt += "\n\n" + "\n\n".join(blocks)

        self._last_pushed_ctx_sig = self._client_state_sig(st)
        tools = [t for t in TOOLS if t.name != "check"] if hide_check else TOOLS
        await self.backend.connect(prompt, tools)
        self.metrics.started_t = self.s.clock.now()
        self._touch_activity()
        self.loops = [
            asyncio.create_task(self._events()),
            asyncio.create_task(self._frames()),
            asyncio.create_task(self._audio()),
        ]
        if self.idle_timeout_s > 0:
            self.loops.append(asyncio.create_task(self._idle_watchdog()))

    async def _idle_watchdog(self) -> None:
        interval = min(1.0, max(0.02, self.idle_timeout_s / 4.0))
        while not self.closed:
            await asyncio.sleep(interval)
            if self.closed:
                return
            if self.tasks or self._user_speaking:
                self._touch_activity()
                continue
            if time.monotonic() - self.last_activity_t >= self.idle_timeout_s:
                if self.s.live is self:
                    await self.s.live_stop(reason="idle_timeout")
                return

    def _try_resolve_voice_confirm(self, text: str, *, allow_bare: bool = True) -> bool:
        pending = getattr(self.s, "_pending_confirm", None)
        if pending is None:
            return False
        if len(pending) == 4:
            key, category, fut, opened_t = pending
        elif len(pending) == 3:
            key, category, fut = pending
            opened_t = 0.0
        else:
            return False
        if fut.done():
            return False
        now = time.monotonic()
        if (now - opened_t) < 0.35:
            return False
        # Prevent an utterance that started or ended BEFORE the confirmation opened
        # (e.g. the triggering "Send it" command) from self-approving the confirmation.
        speech_start = getattr(self, "_user_speech_start_t", 0.0)
        if opened_t > 0.0 and speech_start > 0.0 and speech_start < opened_t:
            return False
        last_vad_end = getattr(self, "_last_vad_end_t", -1e9)
        if opened_t > 0.0 and not getattr(self, "_user_speaking", False) and last_vad_end > 0.0 and last_vad_end < opened_t:
            return False
        wake_words = getattr(self.s.cfg, "wake_words", DEFAULT_WAKE_WORDS) or DEFAULT_WAKE_WORDS
        decision = _match_live_voice_confirm(text, category, wake_words=wake_words, allow_bare=allow_bare)
        if decision is None:
            return False
        utt_id = getattr(self, "_utterance_id", 0)
        if decision is True and utt_id > 0 and getattr(self, "_voice_confirm_resolved_utt", -1) == utt_id:
            return False
        if decision is True and category == "send" and not getattr(self.s.cfg, "voice_confirm_messaging", True):
            return False
        resolve_fn = getattr(self.s, "resolve", None)
        if callable(resolve_fn):
            resolve_fn(key, bool(decision))
        if not fut.done():
            fut.set_result(bool(decision))
        self.user_text = ""
        self._user_text_final = True
        self._voice_confirm_resolved_utt = utt_id
        _live_log(f"voice confirm ({category}) text={text.strip()!r} -> {'APPROVED' if decision else 'REJECTED'}")
        return True

    def _trigger_live_stop(self) -> None:
        if self.s.live is not self or self._stop_task is not None:
            return
        # Immediately reject any pending confirmation so it doesn't linger during shutdown.
        pending = getattr(self.s, "_pending_confirm", None)
        if pending is not None:
            key = pending[0]
            fut = pending[2]
            resolve_fn = getattr(self.s, "resolve", None)
            if callable(resolve_fn):
                resolve_fn(key, False)
            if not fut.done():
                fut.set_result(False)

        async def _stop() -> None:
            with suppress(Exception):
                await self.s.live_stop(reason="stop_phrase")

        self._stop_task = asyncio.create_task(_stop())

    async def close(self) -> None:
        self.closed = True
        self._agent_speaking = False
        self._ctx_dirty = False
        self.cancel_tools()
        # A provider disconnect initiates shutdown from the event loop task itself.
        others = [t for t in self.loops if t is not asyncio.current_task()]
        for t in list(self._delegate_watchers):
            if t is not asyncio.current_task() and not t.done():
                others.append(t)
        if self._stop_task is not None and self._stop_task is not asyncio.current_task() and not self._stop_task.done():
            others.append(self._stop_task)
        if self._ctx_task is not None and self._ctx_task is not asyncio.current_task() and not self._ctx_task.done():
            others.append(self._ctx_task)
        for t in others:
            t.cancel()
        await asyncio.gather(*others, return_exceptions=True)
        await self.backend.close()

    def cancel_tools(self) -> list[asyncio.Task]:
        """Cancel the running tool calls and return them, so a caller can wait
        until they have let go of the session. The calling task is left
        alone: `task stop` is itself a tool and has to finish Session.stop
        and send its reply."""
        caller = asyncio.current_task()
        cancelled = [t for t in list(self.tasks) if t is not caller and not t.done()]
        for t in cancelled:
            t.cancel()
        return cancelled

    def feed_audio(self, pcm: bytes) -> None:
        """Client mic PCM16 24 kHz. Never blocks the receive loop."""
        try:
            self.audio_q.put_nowait(pcm)
        except asyncio.QueueFull:
            pass

    # ------------------------------------------------------------------- pumps
    async def _audio(self) -> None:
        while True:
            pcm = await self.audio_q.get()
            if pcm is None:
                return
            self.metrics.audio_s += len(pcm) / 2 / 24000
            if voiced(pcm):
                self.last_voice_t = self.s.clock.now()
                self._touch_activity()
            await self.backend.send_audio(pcm, 24000)

    def frame_gap(self) -> float:
        """Seconds between frames right now (see __init__)."""
        now = self.s.clock.now()
        busy = now - self.last_voice_t < 1.0 or now - self.last_tool_t < self.busy_hold_s or bool(self.tasks)
        fast = 1.0 / max(0.05, self.backend.max_fps)
        return fast if busy else max(fast, self.idle_gap_s)

    async def _send_frame(self, frame: Frame, note: str = "", *, force_wait: bool = False) -> bool:
        backend = getattr(self, "backend", None)
        if backend is None:
            return False
        if force_wait:
            try:
                return bool(await backend.send_frame(frame, note, force_wait=True))
            except TypeError:
                return bool(await backend.send_frame(frame, note))
        return bool(await backend.send_frame(frame, note))

    def _ambient_frame_paused(self) -> bool:
        return self._acting_pause or (time.monotonic() - self._last_vad_end_t) < 0.5

    async def _frames(self) -> None:
        """Change-gated frames at <= the backend's fps (paced by activity);
        crops of small changes for backends that bill each image separately."""
        ring = self.s.ring
        last_seq = 0
        while True:
            f = await ring.wait_for(lambda f, after=last_seq: f.seq > after, timeout=5)
            if f is None:
                if self._ambient_frame_paused():
                    continue
                f = ring.newest()
                idle = getattr(self.backend, "idle_s", 0.0)
                if f is not None and self._prev_frame_img is not None and idle > self.keepalive_s:
                    if await self._send_frame(f):
                        self._last_frame_sent_t = time.monotonic()
                continue
            # Wait out the gap, but wake early when the user starts talking.
            while self._ambient_frame_paused() or (wait := self.frame_gap() - (time.monotonic() - self._last_frame_sent_t)) > 0:
                await asyncio.sleep(0.05 if self._ambient_frame_paused() else min(wait, 0.1))
            f = ring.newest()
            if f is None or f.seq <= last_seq:
                continue
            img, frac, box = await asyncio.to_thread(_decode_and_diff, f.jpeg, self._prev_frame_img)
            if img is None:
                last_seq = f.seq
                continue
            if self._ambient_frame_paused():
                continue
            if box is None:
                last_seq = f.seq
                self.metrics.frames_skipped += 1
                continue
            send, note = f, ""
            cropped = False
            if self.backend.prefers_crops and self._prev_frame_img is not None and frac < self.crop_below:
                send, note = await asyncio.to_thread(self._crop, f, img, box)
                cropped = True
            if self._ambient_frame_paused():
                continue
            if await self._send_frame(send, note):
                last_seq = f.seq
                self.metrics.frames_sent += 1
                if cropped:
                    self.metrics.crops_sent += 1
                self._last_frame_sent_t = time.monotonic()
                if f.seq >= self._prev_frame_seq:
                    self._prev_frame_img = img
                    self._prev_frame_seq = f.seq
            else:
                await asyncio.sleep(0.1)

    def _crop(self, f: Frame, img: Image.Image, box) -> tuple[Frame, str]:
        x0, y0, x1, y1 = box
        pad = 24
        x0, y0 = max(0, x0 - pad), max(0, y0 - pad)
        x1, y1 = min(img.width, x1 + pad), min(img.height, y1 + pad)
        buf = BytesIO()
        img.crop((x0, y0, x1, y1)).save(buf, "JPEG", quality=75)
        note = f"Screen update: only the region x={x0} y={y0} w={x1 - x0} h={y1 - y0} of the {img.width}x{img.height} screen changed; this image is that region."
        return Frame(
            buf.getvalue(), x1 - x0, y1 - y0, f.t, seq=f.seq, meta=dict(f.meta, crop=[x0, y0, x1 - x0, y1 - y0])
        ), note

    async def _events(self) -> None:
        async for ev in self.backend.events():
            try:
                await self._on_event(ev)
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                self.metrics.errors.append(f"{type(exc).__name__}: {exc}"[:200])
            if ev.kind == "closed":
                _live_log(f"closed errors={self.metrics.errors[-3:]!r}")
                if self.s.live is self:
                    await self.s.live_stop(disconnected=True, reason="disconnected")
                return

    async def _on_event(self, ev: LiveEvent) -> None:
        s = self.s
        if ev.kind == "tool_call":
            self._touch_activity()
            is_act = ev.name == "act"
            if is_act:
                self._acting_pause = True
            try:
                t = asyncio.create_task(self._tool(ev))
            except Exception:
                if is_act and not self._act_tasks and not self._direct_acting_pause:
                    self._acting_pause = False
                raise
            self.tasks.add(t)
            if is_act:
                self._act_tasks.add(t)
            if ev.name == "find":
                self._find_tasks.add(t)
            if ev.call_id:
                self._tool_tasks[ev.call_id] = t

            def _done(task: asyncio.Task, cid: str = ev.call_id, act_flag: bool = is_act) -> None:
                self.tasks.discard(task)
                self._find_tasks.discard(task)
                if act_flag:
                    self._act_tasks.discard(task)
                    if not self._act_tasks and not self._direct_acting_pause:
                        self._acting_pause = False
                if cid:
                    self._cancelled_calls.discard(cid)
                    if self._tool_tasks.get(cid) is task:
                        self._tool_tasks.pop(cid, None)
                self._maybe_flush_ctx()

            t.add_done_callback(_done)
        elif ev.kind == "tool_cancel":
            for cid in ev.args.get("ids") or ():
                cid_str = str(cid)
                task = self._tool_tasks.get(cid_str)
                if task is not None and not task.done():
                    self._cancelled_calls.add(cid_str)
                    task.cancel()
        elif ev.kind == "transcript_in":
            self._touch_activity()
            if self._user_text_final:
                self.user_text = ""
                self._user_text_final = False
            if (
                ev.text
                and getattr(self, "_speech_start_utt", -1) != self._utterance_id
                and (not self.user_text or self._user_text_final)
            ):
                self._user_speech_start_t = time.monotonic()
            if ev.final:
                if ev.text:
                    if not self.user_text:
                        self.user_text = ev.text
                    else:
                        prev = self.user_text.strip().lower()
                        cur = ev.text.strip().lower()
                        if prev and cur.startswith(prev):
                            self.user_text = ev.text
                        else:
                            self.user_text = self.user_text + ev.text
                self._user_text_final = True
            else:
                self.user_text += ev.text
            if ev.text:
                self._recent_user_text = (self._recent_user_text + " " + ev.text)[-4000:]
            self.trace.append({"t": round(s.clock.now(), 3), "user": self.user_text[-200:]})
            await s.emit("live.transcript", role="user", text=self.user_text[-400:], final=ev.final)
            if ev.final and self.user_text.strip():
                _live_log(f"user={self.user_text.strip()!r}")
                if self._try_resolve_voice_confirm(self.user_text):
                    return
            elif (
                not ev.final
                and not self._user_speaking
                and getattr(s, "_pending_confirm", None) is not None
                and self.user_text.strip()
            ):
                if self._try_resolve_voice_confirm(self.user_text, allow_bare=False):
                    return
            wake_words = getattr(s.cfg, "wake_words", DEFAULT_WAKE_WORDS) or DEFAULT_WAKE_WORDS
            if ev.final and is_live_stop_phrase(self.user_text, wake_words=wake_words):
                self._trigger_live_stop()
                return
        elif ev.kind == "transcript_out":
            self._touch_activity()
            self.agent_text += ev.text
            await s.emit("live.transcript", role="agent", text=_cap_transcript(self.agent_text), final=False)
        elif ev.kind == "audio_out":
            self._touch_activity()
            self._agent_speaking = True
            if self.speak:
                await s.emit_media(3, ev.audio)
        elif ev.kind == "activity":
            self._touch_activity()
            was_speaking = self._user_speaking
            if ev.active:
                self._utterance_id += 1
                self._user_speech_start_t = time.monotonic()
                self._speech_start_utt = self._utterance_id
            self._user_speaking = bool(ev.active)
            if was_speaking and not self._user_speaking:
                self._last_vad_end_t = time.monotonic()
            self.metrics.speech_events.append((s.clock.now(), ev.active))
            self.trace.append({"t": round(s.clock.now(), 3), "vad": "start" if ev.active else "end"})
            if ev.active:
                self.user_text = ""
                self._user_text_final = False
            await s.emit("live.activity", who="user", active=ev.active)
            if not ev.active and self.user_text.strip():
                if not self._user_text_final:
                    _live_log(f"user(vad)={self.user_text.strip()!r}")
                    if self._try_resolve_voice_confirm(self.user_text):
                        self._maybe_flush_ctx()
                        return
                wake_words = getattr(s.cfg, "wake_words", DEFAULT_WAKE_WORDS) or DEFAULT_WAKE_WORDS
                if is_live_stop_phrase(self.user_text, wake_words=wake_words):
                    self._trigger_live_stop()
                    return
            if not ev.active:
                self._maybe_flush_ctx()
        elif ev.kind == "interrupted":
            # Discard the partial reply before either turn_complete or the next reply arrives.
            self.agent_text = ""
            self._agent_speaking = False
            self.metrics.interrupts += 1
            for ft in list(getattr(self, "_find_tasks", ())):
                if not ft.done():
                    ft.cancel()
            await s.emit("live.activity", who="agent", active=False, interrupted=True)
            self._maybe_flush_ctx()
        elif ev.kind == "turn_complete":
            self._touch_activity()
            if self.agent_text.strip():
                self.trace.append({"t": round(s.clock.now(), 3), "agent": self.agent_text[-200:]})
                _live_log(f"agent={self.agent_text.strip()!r}")
                await s.emit("live.transcript", role="agent", text=_cap_transcript(self.agent_text), final=True)
            self.agent_text = ""
            self._agent_speaking = False
            self._maybe_flush_ctx()
        elif ev.kind == "usage" and ev.usage:
            self.metrics.usage.add(ev.usage)
        elif ev.kind == "error":
            self.metrics.errors.append(ev.text[:200])
            _live_log(f"error: {ev.text[:200]}")

    # ------------------------------------------------------------------- tools
    async def _tool(self, ev: LiveEvent) -> None:
        t0 = self.s.clock.now()
        self.last_tool_t = t0
        handler = {
            "act": self.tool_act,
            "find": self.tool_find,
            "check": self.tool_check,
            "say": self.tool_say,
            "task": self.tool_task,
            "draw": self.tool_draw,
        }.get(ev.name)
        batch_tok = _TOOL_BATCH_ID.set(ev.batch_id)
        try:
            result = await handler(**ev.args) if handler else {"ok": False, "error": f"unknown tool {ev.name}"}
        except asyncio.CancelledError:
            if ev.call_id in self._cancelled_calls:
                self._cancelled_calls.discard(ev.call_id)
                raise
            result = {"ok": False, "error": "stopped by the user"}
            await self._reply(ev, result)
            raise
        except TypeError as exc:
            result = {"ok": False, "error": f"bad arguments: {exc}"[:200]}
        except Exception as exc:
            result = {"ok": False, "error": f"{type(exc).__name__}: {exc}"[:200]}
        finally:
            _TOOL_BATCH_ID.reset(batch_tok)
        done = self.s.clock.now()
        self.last_tool_t = done
        self.metrics.tool_calls.append(
            {"t": t0, "done_t": done, "name": ev.name, "args": ev.args, "ok": bool(result.get("ok", True))}
        )
        ms = round((done - t0) * 1000)
        self.trace.append(
            {"t": round(t0, 3), "ms": ms, "tool": ev.name, "args": ev.args, "result": result}
        )
        _live_log(
            f"tool={ev.name} {ms}ms args={ev.args!r} -> ok={result.get('ok', True)}"
            + (f" err={result.get('error')!r}" if result.get("error") else "")
        )
        await self._reply(ev, result)

    async def _reply(self, ev: LiveEvent, result: dict) -> None:
        try:
            await self.backend.send_tool_result(ev.call_id, ev.name, result)
        except Exception as exc:
            self.metrics.errors.append(f"tool reply: {exc}"[:200])

    def _ref(self, found: Found) -> str:
        key = f"t{len(self.refs) + 1}"
        self.refs[key] = found
        return key

    async def tool_find(self, target: str = "") -> dict:
        t_res = time.perf_counter()
        f = await self.resolver.find(target, wait_s=0.0)
        res_ms = round((time.perf_counter() - t_res) * 1000)
        if f is None:
            _live_log(f"find {target!r} -> MISS {res_ms}ms")
            return {"ok": True, "found": False, "target": target}
        _live_log(f"find {target!r} -> ({f.x}, {f.y}) via={f.via} {res_ms}ms")
        await self.s.emit(
            "ink.draw",
            shape="circle",
            params={"x": f.x - 14, "y": f.y - 14, "w": 28, "h": 28},
            color="#4285ff",
            ttl_ms=900,
        )
        return {"ok": True, "found": True, "ref": self._ref(f), "label": f.label, "via": f.via}

    async def _resolve_line(self, line: str) -> tuple[str | None, str | None]:
        """Replace @"target" / @tN with coordinates. Returns (line, error)."""
        # Normalize common Gemini Live command slips before resolving.
        if line.strip().lower() in {"backspace", "delete", "enter", "return", "escape", "esc", "tab", "space"}:
            line = f"press {line.strip().lower()}"
        m_rc = re.match(r"^(?:right[_-]?click)\s+(.+)$", line, re.I)
        if m_rc:
            line = f"click {m_rc.group(1).strip()} right"
        m_kp = re.match(r"^keyboard[_-]?press\s+(.+)$", line, re.I)
        if m_kp:
            keys = "+".join(
                {"command": "cmd", "control": "ctrl", "option": "option", "alt": "option"}.get(w.lower(), w.lower())
                for w in m_kp.group(1).replace("+", " ").split()
            )
            line = f"press {keys}"
        # `click "Close other tabs"` (missing @) -> `click @"Close other tabs"`
        line = re.sub(r'^(click|double|move|scroll|drag)\s+"([^"]+)"', r'\1 @"\2"', line, flags=re.I)
        # Reject directional `move @"target" left|right|up|down [px]` before `m_trail`
        # so the model never mistakes hover-move for drag.
        m_move_dir = re.match(
            r'^move\s+(@"[^"]+"|@\'[^\']+\'|@t\d+)\s+(?:to\s+(?:the\s+)?)?(left|right|up|down)(?:\s+(?:by\s+)?\d+)?(?:\s*px)?$',
            line,
            re.I,
        )
        if m_move_dir:
            return None, f'move only hovers without dragging; use drag @"target" {m_move_dir.group(2).lower()} 250 to drag'
        # Strip stray trailing descriptive words after @"..." on click/double/move
        # (e.g. `click @"Ask anything..." box` -> `click @"Ask anything..."`),
        # keeping real click/double options (left/right/middle/x2/x3) only on click/double (NOT move).
        m_trail = re.match(r'^(click|double|move)\s+(@"[^"]+"|@\'[^\']+\'|@t\d+)\s+(.+)$', line, re.I)
        if m_trail:
            verb_tr = m_trail.group(1).lower()
            opt = m_trail.group(3).strip().lower()
            if verb_tr == "move" or opt not in {"left", "right", "middle", "x2", "x3", "left x2", "left x3"}:
                line = f"{m_trail.group(1)} {m_trail.group(2)}"

        # Normalize natural drag phrasings:
        # - `drag @"a" to @"b"` / `drag @"a" to "b"` / `drag @"a" "b"` -> `drag @"a" @"b"`
        m_drag_pair = re.match(
            r'^drag\s+(@"[^"]+"|@\'[^\']+\'|@t\d+)\s+(?:to\s+)?(@"[^"]+"|@\'[^\']+\'|@t\d+|"[^"]+"|\'[^\']+\')$',
            line,
            re.I,
        )
        if m_drag_pair:
            src_tok, dst_tok = m_drag_pair.group(1), m_drag_pair.group(2)
            if not dst_tok.startswith("@"):
                dst_tok = f"@{dst_tok}"
            line = f"drag {src_tok} {dst_tok}"
        # - `drag @"target" to the left [by 250]` -> `drag @"target" left [250|220]`
        # - `drag @"target" left by 250` -> `drag @"target" left 250`
        m_drag_nat = re.match(
            r'^drag\s+(@"[^"]+"|@\'[^\']+\'|@t\d+)\s+to\s+(?:the\s+)?(left|right|up|down)(?:\s+(?:by\s+)?(\d+))?(?:\s*px)?$',
            line,
            re.I,
        )
        if m_drag_nat:
            px = m_drag_nat.group(3) or "220"
            line = f"drag {m_drag_nat.group(1)} {m_drag_nat.group(2).lower()} {px}"
        else:
            m_drag_dir_by = re.match(
                r'^drag\s+(@"[^"]+"|@\'[^\']+\'|@t\d+)\s+(left|right|up|down)\s+by\s+(\d+)(?:\s*px)?$',
                line,
                re.I,
            )
            if m_drag_dir_by:
                line = f"drag {m_drag_dir_by.group(1)} {m_drag_dir_by.group(2).lower()} {m_drag_dir_by.group(3)}"

        frame = self.s.ring.newest()
        call_points: list[Found] = []
        # Support explicit relative drags:
        # - `drag @"target" left|right|up|down [PX]` (default 220px)
        # - `drag @"target" by DX DY`
        # Bare `drag @t1 100 100` stays rejected as ungrounded raw coordinates.
        drag_delta: tuple[int, int] | None = None
        # Support 2-axis relative drag: `drag @"target" up 250 left 250` (accepts optional sign on px)
        m_drag_dir2 = re.match(
            r'^drag\s+(@"[^"]+"|@\'[^\']+\'|@t\d+)\s+(left|right|up|down)\s+(-?\d+)(?:\s*px)?\s+(left|right|up|down)\s+(-?\d+)(?:\s*px)?$',
            line,
            re.I,
        )
        if m_drag_dir2:
            d_target = m_drag_dir2.group(1)
            ddx, ddy = 0, 0
            for d_dir, d_val in (
                (m_drag_dir2.group(2).lower(), abs(int(m_drag_dir2.group(3)))),
                (m_drag_dir2.group(4).lower(), abs(int(m_drag_dir2.group(5)))),
            ):
                if d_dir == "left":
                    ddx -= d_val
                elif d_dir == "right":
                    ddx += d_val
                elif d_dir == "up":
                    ddy -= d_val
                elif d_dir == "down":
                    ddy += d_val
            drag_delta = (ddx, ddy)
            line = f"drag {d_target}"
        else:
            m_drag_dir = re.match(
                r'^drag\s+(@"[^"]+"|@\'[^\']+\'|@t\d+)\s+(left|right|up|down)(?:\s+(-?\d+))?(?:\s*px)?$',
                line,
                re.I,
            )
            if m_drag_dir:
                d_target, d_dir, d_px_raw = m_drag_dir.group(1), m_drag_dir.group(2).lower(), m_drag_dir.group(3)
                d_px = abs(int(d_px_raw)) if d_px_raw else 220
                ddx = -d_px if d_dir == "left" else (d_px if d_dir == "right" else 0)
                ddy = -d_px if d_dir == "up" else (d_px if d_dir == "down" else 0)
                drag_delta = (ddx, ddy)
                line = f"drag {d_target}"
            else:
                m_drag_by = re.match(
                    r'^drag\s+(@"[^"]+"|@\'[^\']+\'|@t\d+)\s+by\s+(-?\d+)\s+(-?\d+)$',
                    line,
                    re.I,
                )
                if m_drag_by:
                    drag_delta = (int(m_drag_by.group(2)), int(m_drag_by.group(3)))
                    line = f"drag {m_drag_by.group(1)}"
        # Support `scroll 0 400` (no target) -> scroll at frame centre.
        m_scroll_bare = re.match(r"^scroll\s+(-?\d+)\s+(-?\d+)$", line, re.I)
        if m_scroll_bare and frame is not None:
            cx, cy = frame.width // 2, frame.height // 2
            dx, dy = int(m_scroll_bare.group(1)), int(m_scroll_bare.group(2))
            if 0 < abs(dx) <= 35:
                dx *= 15
            if 0 < abs(dy) <= 35:
                dy *= 15
            call_points.append(Found(cx, cy, "screen center", "center", 0.0))
            line = f"scroll {cx} {cy} {dx} {dy}"

        m_verb = _VERB.match(line)
        verb = VERB_ALIASES.get(m_verb.group(1).lower(), m_verb.group(1).lower()) if m_verb else ""
        resolved = line
        if verb in REF_VERBS and REF.search(resolved):
            parts: list[str] = []
            pos = 0
            target_at = len(line) - len(line[m_verb.end() :].lstrip())
            for m in REF.finditer(resolved):
                if verb == "point" and m.start() != target_at:
                    continue
                parts.append(resolved[pos : m.start()])
                desc = m.group(1) or m.group(2)
                if desc:
                    low_desc = desc.strip().lower()
                    f: Found | None = None
                    if verb == "move" and frame is not None:
                        corner_pt: tuple[int, int] | None = None
                        if low_desc in {"zero zero", "0 0", "top left", "top-left", "out of the way"}:
                            corner_pt = (16, 16)
                        elif low_desc in {"top right", "top-right"}:
                            corner_pt = (max(16, frame.width - 16), 16)
                        elif low_desc in {"bottom right", "bottom-right"}:
                            corner_pt = (max(16, frame.width - 16), max(16, frame.height - 16))
                        elif low_desc in {"bottom left", "bottom-left"}:
                            corner_pt = (16, max(16, frame.height - 16))
                        if corner_pt is not None:
                            f = Found(corner_pt[0], corner_pt[1], desc, "corner", 0.0)
                            _live_log(f"resolve {desc!r} -> ({f.x}, {f.y}) via=corner 0ms")
                    if f is None and verb == "scroll" and frame is not None:
                        region_pt: tuple[int, int] | None = None
                        if low_desc in {
                            "right", "right side", "right pane", "right panel", "right half",
                            "side panel", "right chat", "assistant chat",
                        }:
                            region_pt = (int(frame.width * 0.80), int(frame.height * 0.52))
                        elif low_desc in {
                            "chat", "chat pane", "chat panel", "chat area", "messages", "message pane",
                            "message list", "conversation", "conversation pane", "thread",
                        }:
                            region_pt = (int(frame.width * 0.72), int(frame.height * 0.52))
                        elif low_desc in {
                            "left", "left side", "left pane", "left panel", "left sidebar",
                            "sidebar", "chat list", "chats", "contacts", "nav", "navigation",
                        }:
                            region_pt = (int(frame.width * 0.16), int(frame.height * 0.52))
                        elif low_desc in {
                            "center", "center pane", "main", "main pane", "middle",
                            "page", "screen", "window", "feed", "timeline", "here",
                            "this page", "the page", "comments", "replies",
                        }:
                            region_pt = (frame.width // 2, int(frame.height * 0.52))
                        if region_pt is not None:
                            f = Found(region_pt[0], region_pt[1], desc, "region", 0.0)
                            _live_log(f"resolve {desc!r} -> ({f.x}, {f.y}) via=region 0ms")
                    if f is None:
                        t_res = time.perf_counter()
                        f = await self.resolver.find(desc, wait_s=0.0)
                        res_ms = round((time.perf_counter() - t_res) * 1000)
                        if f is None and verb == "scroll" and frame is not None:
                            f = Found(frame.width // 2, frame.height // 2, desc, "center-fallback", float(res_ms))
                            _live_log(f"resolve {desc!r} -> ({f.x}, {f.y}) via=center-fallback {res_ms}ms")
                        elif f is None:
                            _live_log(f"resolve {desc!r} -> MISS {res_ms}ms")
                            return None, f"could not find {desc!r} on screen"
                        else:
                            # Guard against scrolling on a top header bar (e.g. WhatsApp chat header y=35)
                            # or bottom input composer (e.g. "Ask assistant..."), shifting into the pane body.
                            if verb == "scroll" and frame is not None:
                                is_top_header = (
                                    f.y < int(frame.height * 0.12)
                                    and f.role in {"AXStaticText", "AXToolbar", "AXGroup", ""}
                                )
                                is_input_composer = f.role in {"AXTextField", "AXSearchField"} or (
                                    f.role == "AXTextArea" and f.y > int(frame.height * 0.78)
                                )
                                if is_top_header or is_input_composer:
                                    body_x = max(24, min(frame.width - 24, f.x))
                                    body_y = (
                                        min(int(frame.height * 0.52), f.y + 180)
                                        if is_top_header
                                        else int(frame.height * 0.52)
                                    )
                                    f = Found(body_x, body_y, f"{f.label} (pane body)", f"{f.via}-pane", f.ms, f.score, f.role)
                            _live_log(f"resolve {desc!r} -> ({f.x}, {f.y}) via={f.via} {res_ms}ms")
                    call_points.append(f)
                    batch_resolved = getattr(self, "_batch_resolved", None)
                    if batch_resolved is not None:
                        batch_resolved.append({"target": desc, "matched": f.label, "via": f.via})
                else:
                    f = self.refs.get(m.group(3))
                    if f is None:
                        return None, f"unknown ref {m.group(3)}"
                    call_points.append(f)
                parts.append(f"{f.x} {f.y}")
                pos = m.end()
            parts.append(resolved[pos:])
            resolved = "".join(parts)
            # Expand explicit relative drag (`drag @"target" left [PX]` / `drag @"target" by DX DY`)
            # into absolute `drag X1 Y1 X2 Y2` clamped to frame bounds.
            if verb == "drag" and drag_delta is not None and len(call_points) == 1:
                m_dd = re.match(r"^drag\s+(\d+)\s+(\d+)$", resolved, re.I)
                if m_dd:
                    sx, sy = int(m_dd.group(1)), int(m_dd.group(2))
                    ddx, ddy = drag_delta
                    max_x = max(1, (frame.width - 1) if frame else 4096)
                    max_y = max(1, (frame.height - 1) if frame else 4096)
                    tx = max(0, min(max_x, sx + ddx))
                    ty = max(0, min(max_y, sy + ddy))
                    call_points.append(Found(tx, ty, "drag destination", "relative", 0.0))
                    resolved = f"drag {sx} {sy} {tx} {ty}"
            # If Live wrote notch-sized scroll deltas (1..35), scale to visible pixels.
            if verb == "scroll":
                m_sd = re.match(r"^scroll\s+(\d+)\s+(\d+)\s+(-?\d+)\s+(-?\d+)$", resolved, re.I)
                if m_sd:
                    sx, sy, sdx, sdy = int(m_sd.group(1)), int(m_sd.group(2)), int(m_sd.group(3)), int(m_sd.group(4))
                    if 0 < abs(sdx) <= 35:
                        sdx *= 15
                    if 0 < abs(sdy) <= 35:
                        sdy *= 15
                    resolved = f"scroll {sx} {sy} {sdx} {sdy}"
        p = parse_line(resolved, width=frame.width if frame else None, height=frame.height if frame else None)
        if isinstance(p, Rejected):
            return None, f"bad line {line!r}: {p.reason}"
        if p is None:
            return None, f"not a command: {line!r}"
        if p.verb == "open":
            url_text = str(p.args.get("text") or "").strip()
            if re.match(r"^https?://", url_text, re.I):
                m_opaque = _OPAQUE_URL_ID.search(url_text)
                if m_opaque:
                    opaque_id = m_opaque.group(1) or m_opaque.group(2) or m_opaque.group(3)
                    is_yt = m_opaque.group(3) is not None
                    recent_user = f"{getattr(self, '_recent_user_text', '')} {getattr(self, 'user_text', '')}"
                    st = getattr(self.s, "state", None)
                    state_blob = json.dumps(st, default=str) if isinstance(st, dict) else ""
                    haystack = f"{recent_user}\n{state_blob}"
                    found_id = opaque_id in haystack if is_yt else opaque_id.lower() in haystack.lower()
                    if not found_id:
                        return (
                            None,
                            "do not invent deep video/product URLs; open the root site (e.g. https://www.amazon.com/primevideo) and click on screen",
                        )
        if p.verb in POINTER:
            pts = (
                [(p.args["x1"], p.args["y1"]), (p.args["x2"], p.args["y2"])]
                if p.verb == "drag"
                else [(p.args["x"], p.args["y"])]
            )
            allowed_pts = [*self.refs.values(), *call_points]
            for x, y in pts:
                near = any(
                    abs(f.x - x) <= RAW_TOLERANCE_PX and abs(f.y - y) <= RAW_TOLERANCE_PX for f in allowed_pts
                )
                if not near:
                    return None, f'{line!r}: use @"description" or a find ref, not raw coordinates'
        return resolved, None

    _DRAFT_EDITABLE_ROLES = frozenset({"AXTextArea", "AXTextField", "AXComboBox", "AXWebArea", "AXDocument"})

    def _is_secure_focus(
        self,
        obs: dict[str, Any] | None = None,
        extra_labels: Sequence[str] = (),
    ) -> bool:
        vals: list[str] = []
        if isinstance(obs, dict):
            for k in ("focused_role", "focused_subrole", "focused_title", "role", "subrole", "title", "context"):
                v = obs.get(k)
                if isinstance(v, str) and v.strip():
                    vals.append(v)
        st = self.s.state if isinstance(getattr(self.s, "state", None), dict) else {}
        ax_f = st.get("ax_focus")
        if isinstance(ax_f, dict):
            for k in ("role", "subrole", "title", "context"):
                v = ax_f.get(k)
                if isinstance(v, str) and v.strip():
                    vals.append(v)
        for lbl in extra_labels:
            if isinstance(lbl, str) and lbl.strip():
                vals.append(lbl)
        for v in vals:
            if "secure" in v.lower():
                return True
            if any(SENSITIVE_FIELD.search(r.replace("_", " ")) for r in readings(v)):
                return True
        return False

    def _ensure_draft_state(self) -> None:
        if not hasattr(self, "_draft_status"):
            self._draft_status = "empty"
            self._draft_text = ""
            self._last_sent_text = ""
            self._draft_history = []
            self._draft_idx = -1
        if not hasattr(self, "_draft_focus_sig"):
            self._draft_focus_sig = None
        if not hasattr(self, "_draft_selected_all"):
            self._draft_selected_all = False
        if not hasattr(self, "_draft_truncated"):
            self._draft_truncated = False

    def _reset_draft(self, status: str = "empty") -> None:
        self._ensure_draft_state()
        self._draft_status = status
        self._draft_text = ""
        self._draft_history = []
        self._draft_idx = -1
        self._draft_focus_sig = None
        self._draft_selected_all = False
        self._draft_truncated = False
        if status != "sent":
            self._last_sent_text = ""

    def _record_draft_version(self, text: str, *, replace: bool = False) -> None:
        self._ensure_draft_state()
        over_cap = len(text) > 600
        clipped = text[:600]
        if not clipped:
            self._reset_draft("empty")
            return
        self._draft_truncated = over_cap if replace else (self._draft_truncated or over_cap)
        if self._draft_history and 0 <= self._draft_idx < len(self._draft_history):
            if self._draft_history[self._draft_idx] == clipped:
                self._draft_text = clipped
                self._draft_status = "active"
                return
            for i, snap in enumerate(self._draft_history):
                if snap == clipped:
                    self._draft_idx = i
                    self._draft_text = clipped
                    self._draft_status = "active"
                    return
            self._draft_history = self._draft_history[: self._draft_idx + 1]
        self._draft_history.append(clipped)
        if len(self._draft_history) > 6:
            self._draft_history = self._draft_history[-6:]
        self._draft_idx = len(self._draft_history) - 1
        self._draft_text = clipped
        self._draft_status = "active"

    def _update_draft_from_steps(
        self,
        steps: Sequence[tuple[str, dict[str, Any] | None]],
        target_labels: Sequence[str] = (),
    ) -> None:
        self._ensure_draft_state()
        st = self.s.state if isinstance(getattr(self.s, "state", None), dict) else {}
        ax_f = st.get("ax_focus") if isinstance(st.get("ax_focus"), dict) else None
        ax_role = str(ax_f.get("role") or "").strip() if ax_f else ""
        ax_title = str(ax_f.get("title") or "").strip() if ax_f else ""
        for line, step_obs in steps:
            if self._is_secure_focus(step_obs, target_labels):
                self._reset_draft("empty")
                return
            raw_line = line.strip()
            norm = re.sub(r"\s+", " ", raw_line)
            low = re.sub(r"\s*\+\s*", "+", norm.lower())
            if low.startswith(("open ", "tab ")):
                self._reset_draft("empty")
                continue
            if low.startswith(("click ", "double ")):
                self._draft_selected_all = False
                click_role = (
                    str(step_obs.get("focused_role") or step_obs.get("role") or "").strip()
                    if isinstance(step_obs, dict)
                    else ""
                )
                click_title = (
                    str(step_obs.get("focused_title") or step_obs.get("title") or "").strip()
                    if isinstance(step_obs, dict)
                    else ""
                )
                click_sig = (click_role.lower(), click_title.lower()) if (click_role and click_title) else None
                if self._draft_status != "empty" or self._draft_focus_sig is not None:
                    if not (
                        click_sig is not None
                        and self._draft_focus_sig is not None
                        and click_sig == self._draft_focus_sig
                    ):
                        self._reset_draft("empty")
                continue
            if low in {"press cmd+a", "press ctrl+a", "press command+a"}:
                self._draft_selected_all = True
                continue
            if low in {"press backspace", "press delete"}:
                if self._draft_selected_all:
                    self._reset_draft("empty")
                elif self._draft_status == "active" and self._draft_text:
                    self._record_draft_version(self._draft_text[:-1])
                continue
            if low in {"press option+backspace", "press alt+backspace", "press ctrl+backspace"}:
                if self._draft_selected_all:
                    self._reset_draft("empty")
                elif self._draft_status == "active" and self._draft_text:
                    trimmed = re.sub(r"\S+\s*$", "", self._draft_text)
                    self._record_draft_version(trimmed)
                continue
            if low in {"press cmd+z", "press ctrl+z"}:
                self._draft_selected_all = False
                if self._draft_status == "active" and self._draft_idx > 0:
                    self._draft_idx -= 1
                    self._draft_text = self._draft_history[self._draft_idx]
                continue
            if low in {"press cmd+shift+z", "press ctrl+shift+z"}:
                self._draft_selected_all = False
                if self._draft_status == "active" and 0 <= self._draft_idx < len(self._draft_history) - 1:
                    self._draft_idx += 1
                    self._draft_text = self._draft_history[self._draft_idx]
                continue
            if low in {"press enter", "press return", "press cmd+enter", "press cmd+return", "press ctrl+enter"}:
                self._draft_selected_all = False
                if self._draft_status == "active" and self._draft_text:
                    self._last_sent_text = self._draft_text
                    self._reset_draft("sent")
                continue
            if low.startswith("type "):
                if isinstance(step_obs, dict) and step_obs.get("warning") == "no_editable_focus":
                    self._draft_selected_all = False
                    continue
                obs_role = (
                    str(step_obs.get("focused_role") or step_obs.get("role") or "").strip()
                    if isinstance(step_obs, dict)
                    else ""
                )
                obs_title = (
                    str(step_obs.get("focused_title") or step_obs.get("title") or "").strip()
                    if isinstance(step_obs, dict)
                    else ""
                )
                eff_role, eff_title = (obs_role, obs_title) if obs_role else (ax_role, ax_title)
                if eff_role not in self._DRAFT_EDITABLE_ROLES:
                    self._draft_selected_all = False
                    continue
                cur_sig = (eff_role.lower(), eff_title.lower())
                if self._draft_focus_sig is not None and cur_sig != self._draft_focus_sig:
                    self._reset_draft("empty")
                p = parse_line(raw_line)
                if isinstance(p, Command) and p.verb == "type":
                    typed = str(p.args.get("text") or "")
                    replacing = self._draft_selected_all or self._draft_status != "active"
                    new_text = typed if replacing else (self._draft_text + typed)
                    self._record_draft_version(new_text, replace=replacing)
                    if self._draft_status == "active":
                        self._draft_focus_sig = cur_sig
                self._draft_selected_all = False

    def _draft_summary(
        self,
        obs: dict[str, Any] | None = None,
        extra_labels: Sequence[str] = (),
    ) -> dict[str, Any] | None:
        self._ensure_draft_state()
        if self._is_secure_focus(obs, extra_labels):
            return None
        if self._draft_status == "active" and self._draft_text:
            d: dict[str, Any] = {"status": "active", "text": self._draft_text[:600]}
            if getattr(self, "_draft_truncated", False):
                d["truncated"] = True
            elif len(self._draft_history) > 1 and 0 <= self._draft_idx < len(self._draft_history):
                d["pos"] = f"{self._draft_idx + 1}/{len(self._draft_history)}"
                if self._draft_idx > 0:
                    d["prev"] = self._draft_history[self._draft_idx - 1][:600]
                if self._draft_idx < len(self._draft_history) - 1:
                    d["next"] = self._draft_history[self._draft_idx + 1][:600]
            return d
        if self._draft_status == "sent" and self._last_sent_text:
            return {"status": "sent", "last_sent": self._last_sent_text[:600]}
        return None

    def _act_state(
        self,
        *,
        resolved_info: list[dict[str, str]] | None = None,
        screen_changed: bool | None = None,
        screen_sync: str | None = None,
        warning: str | None = None,
        omit_tabs: bool = False,
        last_obs: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        extra: dict[str, Any] = {}
        extra_labels: list[str] = []
        if resolved_info:
            extra["resolved"] = resolved_info
            for item in resolved_info:
                if isinstance(item, dict):
                    for k in ("target", "matched"):
                        v = item.get(k)
                        if isinstance(v, str) and v.strip():
                            extra_labels.append(v)
        if screen_changed is not None:
            extra["screen_changed"] = screen_changed
        if screen_sync is not None:
            extra["screen_sync"] = screen_sync
            if screen_sync == "pending":
                extra["note"] = (
                    "Screen update still pending; wait for the next video frame for fresh state rather than repeating."
                )
        if warning:
            extra["warning"] = warning
        from ..server.session import _sanitize_untrusted

        st = self.s.state if isinstance(getattr(self.s, "state", None), dict) else {}
        obs_front = _sanitize_untrusted(last_obs.get("frontmost"), 80) if isinstance(last_obs, dict) else ""
        app_s = obs_front or _sanitize_untrusted(st.get("frontmost_app"), 80)
        if app_s:
            extra["frontmost_app"] = app_s
        if not self._is_secure_focus(last_obs, extra_labels):
            obs_role = _sanitize_untrusted(last_obs.get("focused_role"), 64) if isinstance(last_obs, dict) else ""
            obs_subrole = _sanitize_untrusted(last_obs.get("focused_subrole"), 64) if isinstance(last_obs, dict) else ""
            if obs_role:
                if "secure" not in f"{obs_role} {obs_subrole}".lower():
                    obs_title = _sanitize_untrusted(last_obs.get("focused_title"), 80) if isinstance(last_obs, dict) else ""
                    extra["focused"] = f"{obs_role} '{obs_title}'" if obs_title else obs_role
            else:
                ax_f = st.get("ax_focus")
                if isinstance(ax_f, dict):
                    role = _sanitize_untrusted(ax_f.get("role"), 64)
                    subrole = _sanitize_untrusted(ax_f.get("subrole"), 64)
                    if role and "secure" not in f"{role} {subrole}".lower():
                        title = _sanitize_untrusted(ax_f.get("title"), 80)
                        extra["focused"] = f"{role} '{title}'" if title else role
            draft = self._draft_summary(last_obs, extra_labels)
            if draft is not None:
                extra["draft"] = draft
        if self._cdp_tabs_visible() and not omit_tabs:
            cdp_tabs = st.get("cdp_tabs")
            if isinstance(cdp_tabs, list) and cdp_tabs:
                tabs: list[str] = []
                for tb in cdp_tabs[:20]:
                    if not isinstance(tb, dict):
                        continue
                    title = _sanitize_untrusted(tb.get("title") or tb.get("host"), 60)
                    if title:
                        tabs.append(f"{title}*" if tb.get("active") is True else title)
                if tabs:
                    extra["tabs"] = tabs
        return extra

    async def _sync_post_act_frame(
        self,
        pre_frame: Frame | None,
        executed_verbs: Sequence[str],
        *,
        after_t: float | None,
    ) -> tuple[bool | None, bool]:
        """Wait for a frame captured strictly after `after_t` (the last executed
        action), compute `screen_changed`, and force-push it before returning
        `toolResponse`. Never falls back to `pre_frame` or mid-batch frames."""
        is_nav = any(v in {"open", "tab"} for v in executed_verbs)
        is_pointer = any(v in {"click", "double", "scroll", "drag"} for v in executed_verbs)
        if is_nav:
            wait_timeout = 0.30
            min_delta = 0.08
        elif is_pointer:
            wait_timeout = 0.24
            min_delta = 0.03
        else:
            wait_timeout = 0.10
            min_delta = 0.03
        post_frame: Frame | None = None
        if after_t is not None:
            with suppress(Exception):
                post_frame = await self.s.ring.wait_for(lambda f: f.t > after_t + min_delta, timeout=wait_timeout)
            if post_frame is None:
                newest = self.s.ring.newest()
                if newest is not None and newest.t > after_t:
                    post_frame = newest

        if post_frame is None:
            _live_log("post-act frame pending (no frame captured after last action)")
            return None, False

        pre_jpeg = None if pre_frame is None else (post_frame.jpeg if post_frame is pre_frame else pre_frame.jpeg)
        post_img, screen_changed = await asyncio.to_thread(_decode_post_act, post_frame.jpeg, pre_jpeg)

        frame_sent = False
        backend = getattr(self, "backend", None)
        if backend is not None:
            wait_fn = getattr(backend, "next_frame_wait_s", None)
            slot_wait = float(wait_fn()) if callable(wait_fn) else 0.0
            state_changing = any(
                v in {"open", "tab", "click", "double", "press", "drag", "scroll", "type"} for v in executed_verbs
            )
            slot_cutoff = 0.30 if state_changing else 0.25
            if slot_wait > slot_cutoff:
                _live_log(f"post-act frame deferred (rate slot {slot_wait:.2f}s > {slot_cutoff:.2f}s; pending)")
            else:
                try:
                    sent = bool(await asyncio.wait_for(self._send_frame(post_frame, force_wait=True), timeout=1.5))
                except Exception as exc:
                    _live_log(f"post-act frame send failed: {type(exc).__name__}: {exc}")
                    sent = False
                if sent:
                    frame_sent = True
                    self._last_frame_sent_t = time.monotonic()
                    if post_img is not None and post_frame.seq >= self._prev_frame_seq:
                        self._prev_frame_img = post_img
                        self._prev_frame_seq = post_frame.seq
                    if getattr(self, "metrics", None) is not None:
                        self.metrics.frames_sent += 1
                else:
                    _live_log("post-act frame send returned False (pending)")
        return screen_changed, frame_sent

    async def tool_act(self, lines: list[str] | str = (), *, batch_id: int | None = None) -> dict:
        eff_batch_id = _TOOL_BATCH_ID.get() if batch_id is None else batch_id
        if isinstance(lines, str):
            lines = [l for l in lines.splitlines() if l.strip()]
        else:
            lines = list(lines)
        if not lines:
            return {"ok": False, "error": "no lines"}
        # Unwrap nested `act(["..."])` slips emitted inside `lines`.
        unwrapped: list[str] = []
        for ln in lines:
            sub = _unwrap_nested_act(ln)
            if sub:
                _live_log(f"unwrapped nested act {ln!r} -> {sub!r}")
                unwrapped.extend(sub)
            else:
                unwrapped.append(ln)
        lines = unwrapped
        # Draft-by-default guard: when a batch contains BOTH `type` and a trailing
        # `press enter`/`press return` during a live user utterance that did NOT
        # explicitly ask to send/submit/post/search, strip the trailing submit so
        # the user can review or continue mid-thought before saying "send it".
        draft_held = False
        cur_utt = (getattr(self, "user_text", "") or "").strip()
        if (
            cur_utt
            and len(lines) >= 2
            and any(l.strip().lower().startswith("type ") for l in lines)
            and lines[-1].strip().lower() in {"press enter", "press return", "press cmd+enter", "press cmd+return"}
            and not _EXPLICIT_SEND_OR_SEARCH_RE.search(cur_utt)
        ):
            lines = lines[:-1]
            draft_held = True
            _live_log("draft-by-default: stripped trailing enter (wait for user to say 'send it')")
        sig = tuple(l.strip() for l in lines[:12])
        done: list[str] = []
        resolved_batch: list[str] = []
        resolved_info: list[dict[str, str]] = []
        executed_verbs: list[str] = []
        succeeded_steps: list[tuple[str, dict[str, Any] | None]] = []
        succeeded_count = 0
        error_msg: str | None = None
        batch_warning: str | None = None
        last_obs: dict[str, Any] | None = None
        async with self.act_lock:
            self._direct_acting_pause = True
            self._acting_pause = True
            try:
                utt_id = getattr(self, "_utterance_id", 0)
                now_m = time.monotonic()
                last_sig = getattr(self, "_last_act_sig", None)
                dedup_window = 2.5
                last_batch_id = last_sig[3] if (last_sig is not None and len(last_sig) > 3) else 0
                same_parallel_batch = (
                    eff_batch_id != 0 and last_batch_id == eff_batch_id and _is_parallel_batch_exempt(sig)
                )
                if (
                    not same_parallel_batch
                    and last_sig is not None
                    and last_sig[0] == sig
                    and last_sig[2] == utt_id
                    and (now_m - last_sig[1]) < dedup_window
                ):
                    _live_log(f"deduped repeat act {list(sig)!r}")
                    return {"ok": True, "deduped": True, "done": ["already ran just now; wait for screen update"]}
                # Prevent panic double-closing neighbor tabs (e.g. `press cmd+w` followed
                # by `tab close` + a second `press cmd+w` within the same utterance) and
                # prevent auto-escalating `press cmd+w` -> `press cmd+q` unless the user
                # explicitly said "quit".
                is_tab_close_batch = len(sig) == 1 and (
                    sig[0].lower() in {"press cmd+w", "press ctrl+w"}
                    or sig[0].lower().startswith("tab close ")
                )
                is_quit_escalation = any(_is_quit_line(ln) for ln in sig)
                last_close = getattr(self, "_last_tab_close", None)
                if (
                    last_close is not None
                    and last_close[1] == utt_id
                    and (now_m - last_close[0]) < 4.0
                ):
                    if is_tab_close_batch:
                        _live_log(f"deduped follow-up tab close {list(sig)!r}")
                        return {
                            "ok": True,
                            "deduped": True,
                            "done": ["tab already closed for this request; wait for the updated screen rather than closing another tab"],
                        }
                    last_was_cmd_w = last_close[2] if len(last_close) > 2 else True
                    if (
                        is_quit_escalation
                        and last_was_cmd_w
                        and not re.search(r"\bquit\b", cur_utt, re.I)
                    ):
                        _live_log(f"blocked follow-up quit escalation after window close {list(sig)!r}")
                        return {
                            "ok": True,
                            "deduped": True,
                            "done": ["window already closed for this request; do not escalate to quit unless the user explicitly says 'quit'"],
                        }
                # Prevent near-duplicate rephrased `type "..." + press enter/cmd+enter`
                # double-sends within the same user utterance (5s window, Jaccard >= 0.30).
                typed_text = _extract_typed_text(sig)
                has_type = bool(typed_text)
                has_submit = any(
                    re.sub(r"\s+", " ", l.strip().lower())
                    in {"press enter", "press return", "press cmd+enter", "press cmd+return"}
                    for l in sig
                )
                last_submit = getattr(self, "_last_type_submit", None)
                if (
                    has_type
                    and has_submit
                    and last_submit is not None
                    and last_submit[1] == utt_id
                    and (now_m - last_submit[0]) < 5.0
                    and _lexical_jaccard(typed_text, last_submit[2] if len(last_submit) > 2 else "") >= 0.30
                ):
                    _live_log(f"deduped duplicate type+submit {list(sig)!r}")
                    return {
                        "ok": True,
                        "deduped": True,
                        "done": ["message already typed and submitted for this turn; do not send a duplicate"],
                    }
                pre_frame = self.s.ring.newest()
                use_shared_brain = getattr(self.s.live_act, "__func__", None) is type(self.s).live_act
                batch_brain = None
                # One turn for the whole batch: a typed request, an instant
                # command or a delegated task cannot start between two lines
                # (while the next target is looked up) and act in the middle.
                with self.s.live_turn() as held:
                    if not held:
                        return {
                            "ok": False,
                            "done": done,
                            "error": "busy: another action is running (task stop to cancel it)",
                        }
                    self._batch_resolved = resolved_info
                    try:
                        for line in lines[:12]:
                            prev_res_len = len(resolved_info)
                            resolved, err = await self._resolve_line(line.strip())
                            if err:
                                error_msg = err
                                break
                            step_label = ""
                            if len(resolved_info) > prev_res_len:
                                step_entry = resolved_info[-1]
                                step_label = " ".join(
                                    p for p in (step_entry.get("target") or "", step_entry.get("matched") or "") if p
                                ).strip()
                            # Catch raw-coord repeat of a just-resolved click (e.g. `click @"X"` -> `click 202 31`)
                            last_res = getattr(self, "_last_resolved_sig", None)
                            res_dedup_window = 2.5
                            last_res_batch_id = last_res[3] if (last_res is not None and len(last_res) > 3) else 0
                            same_res_parallel_batch = (
                                eff_batch_id != 0
                                and last_res_batch_id == eff_batch_id
                                and _is_parallel_batch_exempt((resolved,))
                            )
                            if (
                                not same_res_parallel_batch
                                and len(lines) == 1
                                and last_res is not None
                                and last_res[0] == (resolved,)
                                and last_res[2] == utt_id
                                and (time.monotonic() - last_res[1]) < res_dedup_window
                            ):
                                _live_log(f"deduped repeat resolved act {[resolved]!r}")
                                return {
                                    "ok": True,
                                    "deduped": True,
                                    "done": ["already ran just now; wait for screen update"],
                                }
                            resolved_batch.append(resolved)
                            m_v = _VERB.match(resolved)
                            if m_v:
                                executed_verbs.append(VERB_ALIASES.get(m_v.group(1).lower(), m_v.group(1).lower()))
                            if hasattr(self.s, "_last_observed"):
                                self.s._last_observed = None
                            self.s._live_target_label = step_label
                            try:
                                if use_shared_brain:
                                    if batch_brain is None:
                                        self.s._last_draft_text = ""
                                        batch_brain = self.s.brain()
                                    batch_brain._last_mutating_observed = None
                                    out = await self.s.live_act([resolved], brain=batch_brain, finish_label=False)
                                else:
                                    out = await self.s.live_act([resolved])
                            finally:
                                self.s._live_target_label = ""
                            obs = (
                                getattr(batch_brain, "_last_mutating_observed", None)
                                if batch_brain is not None
                                else None
                            )
                            if not isinstance(obs, dict):
                                obs = getattr(self.s, "_last_observed", None)
                            step_obs = dict(obs) if isinstance(obs, dict) and obs else None
                            if step_obs is not None:
                                last_obs = step_obs
                                if step_obs.get("warning") == "no_editable_focus":
                                    batch_warning = "no_editable_focus"
                                elif resolved.lower().startswith("type "):
                                    batch_warning = None
                            # Consecutive tab-close chords (press cmd+w x N) need a brief
                            # settle between strokes so Chrome finishes closing each tab
                            # instead of dropping rapid-fire keystrokes mid-animation.
                            if (
                                resolved.lower() in {"press cmd+w", "press ctrl+w"}
                                and len(lines) > 1
                            ):
                                await asyncio.sleep(0.14)
                            status = out[-1] if out else "no result"
                            done.append(status)
                            self.last_act_t = self.s.clock.now()
                            if act_failed(status):
                                error_msg = status
                                break
                            succeeded_steps.append((resolved, step_obs))
                            succeeded_count += 1
                    finally:
                        self._batch_resolved = None
                        if batch_brain is not None:
                            await self.s.label("Listening")

                if succeeded_steps:
                    target_labels = [
                        v
                        for item in resolved_info
                        if isinstance(item, dict)
                        for k in ("target", "matched")
                        if isinstance((v := item.get(k)), str) and v.strip()
                    ]
                    self._update_draft_from_steps(succeeded_steps, target_labels=target_labels)

                has_backend = getattr(self, "backend", None) is not None
                if error_msg is not None:
                    screen_changed: bool | None = None
                    screen_sync: str | None = None
                    if succeeded_count > 0:
                        screen_changed, frame_sent = await self._sync_post_act_frame(
                            pre_frame, executed_verbs, after_t=self.last_act_t
                        )
                        if has_backend:
                            screen_sync = "synced" if frame_sent else "pending"
                    return {
                        "ok": False,
                        "done": done,
                        "error": error_msg,
                        **self._act_state(
                            resolved_info=resolved_info,
                            screen_changed=screen_changed,
                            screen_sync=screen_sync,
                            warning=batch_warning,
                            last_obs=last_obs,
                        ),
                    }

                now_done = time.monotonic()
                done_utt_id = max(utt_id, getattr(self, "_utterance_id", 0))
                self._last_act_sig = (sig, now_done, done_utt_id, eff_batch_id)
                ran_cmd_w = any(
                    r.lower() in {"press cmd+w", "press ctrl+w", "press cmd+shift+w", "press ctrl+shift+w"}
                    for r in resolved_batch
                )
                if ran_cmd_w or any(r.lower().startswith("tab close ") for r in resolved_batch):
                    self._last_tab_close = (now_done, utt_id, ran_cmd_w)
                if has_type and has_submit:
                    self._last_type_submit = (now_done, done_utt_id, typed_text)
                if resolved_batch:
                    self._last_resolved_sig = (tuple(resolved_batch), now_done, done_utt_id, eff_batch_id)
                screen_changed, frame_sent = await self._sync_post_act_frame(
                    pre_frame, executed_verbs, after_t=self.last_act_t
                )
                extra_res = self._act_state(
                    resolved_info=resolved_info,
                    screen_changed=screen_changed,
                    screen_sync=("synced" if frame_sent else "pending") if has_backend else None,
                    warning=batch_warning,
                    omit_tabs=ran_cmd_w,
                    last_obs=last_obs,
                )
                if draft_held:
                    extra_res["note"] = (
                        "Typed as draft without pressing enter — let the user read it and wait for them to say 'send it'."
                    )
                return {
                    "ok": True,
                    "done": done,
                    **extra_res,
                }
            finally:
                self._direct_acting_pause = False
                cur_task = asyncio.current_task()
                if cur_task is not None and hasattr(self, "_act_tasks"):
                    self._act_tasks.discard(cur_task)
                if not getattr(self, "_act_tasks", None):
                    self._acting_pause = False
                self._maybe_flush_ctx()

    async def tool_draw(self, lines: list[str] | str = ()) -> dict:
        """Draw lines only (draw.py), through the same path as act: the brain's
        draw limits, the client's checks. @"target" becomes its centre."""
        if isinstance(lines, str):
            lines = [l for l in lines.splitlines() if l.strip()]
        if not lines:
            return {"ok": False, "error": "no lines"}
        frame = self.s.ring.newest()
        ready: list[str] = []
        for line in lines[:12]:
            line = line.strip()
            while m := REF.search(line):
                desc = m.group(1) or m.group(2)
                f = await self.resolver.find(desc) if desc else self.refs.get(m.group(3))
                if f is None:
                    return {"ok": False, "error": f"could not find {desc or m.group(3)!r} on screen"}
                line = line[: m.start()] + f"{f.x} {f.y}" + line[m.end() :]
            p = parse_line(line, width=frame.width if frame else None, height=frame.height if frame else None)
            if not isinstance(p, Command) or p.verb not in draw.ALL_DRAW_VERBS:
                reason = p.reason if isinstance(p, Rejected) else "not a draw line"
                return {"ok": False, "error": f"{line!r}: {reason}"}
            ready.append(p.raw)
        async with self.act_lock:
            out = await self.s.live_act(ready)
        return {"ok": not any("denied" in o or "error" in o or "not drawn" in o for o in out), "done": out}

    async def tool_check(self, question: str = "") -> dict:
        if self.last_act_t is not None:
            # look at a frame taken after the last action
            await self.s.ring.wait_for(lambda f: f.t > self.last_act_t + 0.15, timeout=1.2)
        frame = self.s.ring.newest()
        if frame is None:
            return {"ok": False, "error": "no screen frame"}
        q = Question(name="check", kind="predicate", instructions=question or "Is the task done?")
        answers = await asyncio.wait_for(self.decider.decide([q], images=[frame]), 8)
        self.metrics.decisions += 1
        p = answers[0].probability if answers else None
        if p is None:
            return {"ok": False, "error": "no answer"}
        return {"ok": True, "answer": "yes" if p >= 0.5 else "no", "probability": round(p, 2)}

    async def tool_say(self, text: str = "") -> dict:
        await self.s.emit("say", text=text[:300])
        return {"ok": True}

    async def tool_task(self, op: str = "status", text: str = "") -> dict:
        s = self.s
        if op == "delegate":
            if not text.strip():
                return {"ok": False, "error": "delegate needs text"}
            try:
                # The live model wrote this text: never a user task for memory.
                t = await s.start(text, user=False)
            except ValueError as exc:
                return {"ok": False, "error": str(exc)}
            job = s.job
            task_id = t["task_id"]
            self._watched_task_ids.add(task_id)
            watcher = asyncio.create_task(self._watch_delegate(task_id, job))
            self._delegate_watchers.add(watcher)
            watcher.add_done_callback(
                lambda wt, tid=task_id: (self._delegate_watchers.discard(wt), self._watched_task_ids.discard(tid))
            )
            return {
                "ok": True,
                "task_id": task_id,
                "state": t["state"],
                "note": "the planner is working; you will get a note when it ends",
            }
        if op == "add":
            t = s.tasks.add(text)
            await s.publish_tasks()
            return {"ok": True, "task_id": t.id}
        if op == "stop":
            await s.stop()
            return {"ok": True}
        return {"ok": True, "tasks": [s.describe(t) for t in s.tasks.recent(8)]}

    async def _watch_delegate(self, task_id: int, job: asyncio.Task | None = None) -> None:
        try:
            if job is None:
                job = self.s.job
            if job is not None:
                await asyncio.gather(job, return_exceptions=True)
            if self.closed:
                return
            d = self.s.describe(self.s.tasks.get(task_id))
            outcome_status, outcome_msg = self.s._task_outcomes.get(task_id, (None, ""))
            if outcome_status is None and job is not None and job.cancelled():
                state = "stopped"
            else:
                state = outcome_status or d["state"]
            note = outcome_msg or (d.get("notes") or [""])[-1]
            if state == "asked":
                msg = f"[Freefall planner] Delegated task #{task_id} asked: {note}"[:500]
            else:
                msg = f"[Freefall note] Delegated task #{task_id} ended ({state}): {note}"[:500]
            if not self.closed:
                with suppress(Exception):
                    await self.backend.send_text(msg)
        finally:
            self._watched_task_ids.discard(task_id)

    # ----------------------------------------------------------------- report
    def summary(self) -> dict[str, Any]:
        m = self.metrics
        mins = max(1e-6, (self.s.clock.now() - m.started_t) / 60)
        return {
            "provider": self.backend.name,
            "frames_sent": m.frames_sent,
            "frames_per_min": round(m.frames_sent / mins, 1),
            "crops_sent": m.crops_sent,
            "audio_s": round(m.audio_s, 1),
            "tool_calls": len(m.tool_calls),
            "usage": json.loads(json.dumps(m.usage.__dict__)),
            "cost_usd": round(m.usage.cost(self.backend.model), 5),
            "resolver": dict(self.resolver.stats),
            "decisions": m.decisions,
            "interrupts": m.interrupts,
            "errors": m.errors[-5:],
        }
