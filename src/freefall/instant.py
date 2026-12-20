"""Instant commands: a small English grammar matched before any model call.

    open <app or folder>       -> open "<name>"
    scroll up|down [N]         -> scroll X Y 0 DY   (N notches of 3 lines, default 3)
    scroll down a [full] page | page down | scroll up 2 pages | half a page
                               -> scroll X Y 0 DY   (a page is 85% of the frame height)
    next tab | previous tab    -> press control+tab | press control+shift+tab
    zoom in | zoom out         -> press cmd+= | press cmd+-   (ctrl on Windows and Linux)
    find | open the find bar | go back | go forward | reload | new tab | undo
    (and Spanish: buscar en esta página, atrás, adelante, recargar, nueva pestaña, deshacer)
                               -> press cmd+f | cmd+[ | cmd+] | cmd+r | cmd+t | cmd+z
                                  (ctrl+f, alt+left, alt+right, ctrl+r, ctrl+t, ctrl+z off macOS)
                                  all but undo only in a known browser (is_browser)
    press <key chord>          -> press <chord>
    click | double click | right click   -> at the pointer
    type <text>                -> type "<text>"
    again | a little more      -> within 15 s of a scroll: the same scroll
                                  (a little more: half of it)
    another page | one more page -> the same scroll again within 15 s, else one page down

A match becomes ordinary command lines. The session runs them through the
safety gate and its mode (dry-run, background, drive) exactly like lines a
model wrote. Anything else, including a phrase that only looks like one of
these ("open the settings and turn on dark mode", "type a reply to Anna"),
returns None and goes to the model as before. No model, network or key is
needed for a match.
"""

from __future__ import annotations

import math
import os
import re
import sys
import time
from dataclasses import dataclass
from typing import Iterable

from .act.keys import parse_combo
from .platforms import resolve_platform
from .commands import MAX_TYPE_CHARS, quote
from .commands import MAX_OPEN_CHARS as MAX_LINK_CHARS
from .open_links import instant_link, link_error

REPEAT_WINDOW_S = 15.0
NOTCH_PX = 120  # one scroll notch: 3 lines of 40 px in screenshot space
DEFAULT_NOTCHES = 3
MAX_NOTCHES = 30
MAX_OPEN_CHARS = 60
PAGE_FRACTION = 0.85  # a page: this much of the frame height, so a little context stays
MAX_PAGES = 10

# Words that make a phrase a task for the model rather than an instant command.
_TASKY = re.compile(
    r"\b(and|then|in|into|on|onto|to|with|for|from|at|about|after|before|until|so|that|which|if)\b|[,;:!?]", re.I
)
_ARTICLE = re.compile(r"^(a|an|the|my|some|this|that|new)\b", re.I)
_OPEN_NAME = re.compile(r"^[\w .'&+~/-]+$")
_POLITE = re.compile(
    r"^(?:(?:um|uh|well|so|okay|ok|please)[,\s]+|hey\s+freefall[,\s]+|freefall[,\s]+|(?:can|could|would)\s+you\s+|go\s+ahead\s+and\s+|just\s+)+",
    re.I,
)
# For trailing words (also app, folder and key below), match only the last
# separator and strip the rest. On a miss, \s+ retries at every space in a run.
_PLEASE_SUFFIX = re.compile(r"\splease[.!?]*$", re.I)
_SCROLL = re.compile(
    r"^scroll\s+(up|down)(?:\s+(?:by\s+)?(\d{1,3})(?:\s+(?:times|notches|steps|lines))?|\s+(a\s+(?:little\s+)?bit|a\s+little|a\s+lot|more))?$",
    re.I,
)
_NUM = {"a": 1, "one": 1, "1": 1, "two": 2, "three": 3, "four": 4, "five": 5}
_PAGE_SCROLL = re.compile(
    r"^(?:scroll|go|move)\s+(up|down)\s+(?:by\s+)?"
    r"(?:(half)\s+(?:a\s+|of\s+a\s+)?|(a|one|two|three|four|five|\d{1,2})\s+(?:full\s+|whole\s+|entire\s+)?)"
    r"(?:page|screen)s?$",
    re.I,
)
_PAGE_KEY = re.compile(r"^page\s+(up|down)$", re.I)
_SCROLL_EDGE = re.compile(
    r"^(?:scroll|go|jump)\s+(?:all\s+the\s+way\s+)?(?:to\s+(?:the\s+)?)?(top|bottom)(?:\s+of\s+(?:the\s+)?page)?$",
    re.I,
)
_ANOTHER_PAGE = re.compile(r"^(?:another|one\s+more|next)\s+(?:full\s+)?(?:page|screen)$|^another(?:\s+one)?$", re.I)
_TAB = re.compile(r"^(?:(?:go|switch)\s+to\s+)?(?:the\s+)?(next|previous|prev)\s+tab$", re.I)
_ZOOM = re.compile(r"^zoom\s+(in|out)$", re.I)
_CLICK = re.compile(r"^(?:(double|right)[\s-]+)?click(?:\s+(?:here|there|it|that))?$", re.I)
# Common app shortcuts, English and Spanish, by exact phrasing only: anything
# longer ("find Jev on this page", "go back to the inbox") goes to the model.
# Each is one key chord, so nothing is typed and no text field is involved.
_SHORTCUT_PHRASES = {
    "find": (
        r"find|find\s+(?:on|in)\s+(?:this\s+|the\s+)?page|(?:open|show)\s+(?:the\s+)?find(?:\s+bar)?"
        r"|search\s+(?:on\s+)?(?:this|the)\s+page"
        r"|abr[ea]\s+(?:la\s+)?barra\s+de\s+b[uú]squeda|buscar\s+en\s+(?:la|esta)\s+p[aá]gina"
    ),
    "back": r"(?:go\s+)?back|go\s+back\s+a\s+page|(?:ir\s+)?atr[aá]s|vuelve\s+atr[aá]s|volver(?:\s+atr[aá]s)?|regresar",
    "forward": r"go\s+forward|(?:ir\s+)?adelante|avanzar",  # a bare "forward" could mean an email
    "reload": (
        r"(?:reload|refresh)(?:\s+(?:the|this)\s+page)?"
        r"|(?:recarga|recargar|actualiza|actualizar)(?:\s+(?:la|esta)\s+p[aá]gina)?"
    ),
    "new_tab": r"(?:open\s+)?(?:a\s+)?new\s+tab|(?:abr[ea]\s+)?(?:una\s+)?nueva\s+pesta[nñ]a",
    "history": r"(?:open|show)\s+(?:the\s+)?history|history|(?:abr[ea]|mostrar)\s+(?:el\s+)?historial|historial",
    "bookmarks": r"(?:open|show)\s+(?:the\s+)?bookmarks|bookmarks|(?:abr[ea]|mostrar)\s+(?:los\s+)?marcadores|marcadores",
    "downloads": r"(?:open|show)\s+(?:the\s+)?downloads|downloads|(?:abr[ea]|mostrar)\s+(?:las\s+)?descargas|descargas",
    "close_tab": r"close\s+(?:the\s+|this\s+)?tab|cerrar\s+(?:la\s+|esta\s+)?pesta[nñ]a",
    "reopen_tab": r"(?:reopen|restore)\s+(?:the\s+)?(?:last\s+|closed\s+)?tab|reabrir\s+(?:la\s+)?(?:[uú]ltima\s+)?pesta[nñ]a",
    "address_bar": (
        r"(?:focus|select|go\s+to|open)\s+(?:the\s+)?(?:address|url|location)\s+bar"
        r"|address\s+bar|barra\s+de\s+direcciones"
    ),
    "undo": r"undo(?:\s+(?:that|it|this))?|deshac(?:er|e)(?:\s+eso)?",
    "redo": r"redo(?:\s+(?:that|it|this))?|rehacer(?:\s+eso)?",
    "settings": (
        r"(?:open|show)\s+(?:the\s+)?(?:app\s+)?(?:settings|preferences)|(?:settings|preferences)"
        r"|(?:abr[ea]\s+)?(?:la\s+)?configuraci[oó]n|preferencias"
    ),
    "copy": r"copy(?:\s+(?:that|it|this|selection))?|copiar(?:\s+eso)?",
    "paste": r"paste(?:\s+(?:that|it|this|here))?|pegar(?:\s+(?:eso|aqu[ií]))?",
    "select_all": r"select\s+all|seleccionar\s+todo",
    "save": r"save(?:\s+(?:that|it|this|the\s+file|the\s+document))?|guardar(?:\s+(?:el\s+archivo|eso))?",
}
_SHORTCUT = re.compile("^(?:" + "|".join(f"(?P<{name}>{rx})" for name, rx in _SHORTCUT_PHRASES.items()) + ")$", re.I)
# These keys mean something else outside a browser: cmd+r is Run in Xcode and
# Reply in Mail, cmd+[ outdents in code editors, cmd+t opens the Fonts panel
# in Mail, cmd+f finds in the source, not on a page. They run locally only
# when the app input goes to is a known browser; anywhere else (or when the
# brain does not know the app) the phrase goes to the model. Undo/redo/copy/
# paste/select_all/save/settings are global.
BROWSER_ONLY = frozenset(
    {
        "find",
        "back",
        "forward",
        "reload",
        "new_tab",
        "history",
        "bookmarks",
        "downloads",
        "close_tab",
        "reopen_tab",
        "address_bar",
    }
)
# In-app UI nouns that a user says "open <noun>" for without meaning a macOS
# app bundle. Rejected by instant `open` unless an explicit app/application/
# folder suffix is given or an installed macOS app has that exact name.
_OPEN_UI_NOUNS = frozenset(
    {
        "menu",
        "sidebar",
        "drawer",
        "panel",
        "inspector",
        "toolbar",
        "modal",
        "dialog",
        "popup",
        "dropdown",
        "profile",
        "account",
        "notifications",
        "inbox",
        "thread",
        "chat",
        "comments",
        "details",
        "info",
        "filters",
        "filter",
        "search",
        "help",
        "about",
        "link",
        "article",
        "video",
        "image",
        "photo",
        "post",
        "email",
        "message",
        "draft",
        "compose",
        "cart",
        "checkout",
        "billing",
        "extensions",
        "plugins",
        "console",
        "devtools",
        "dev tools",
        "developer tools",
        "tab",
        "tabs",
        "window",
        "windows",
        "settings",
        "preferences",
        "history",
        "bookmarks",
        "file",
        "document",
        "page",
        "result",
        "first result",
        "top result",
    }
)
# Trailing UI words that indicate an in-app element rather than a macOS app
# ("open the high margin tab", "open the first result", "open Sarah's chat").
_OPEN_UI_SUFFIXES = frozenset(
    {
        "tab",
        "tabs",
        "window",
        "windows",
        "page",
        "link",
        "chat",
        "thread",
        "email",
        "message",
        "result",
        "menu",
        "sidebar",
        "drawer",
        "panel",
        "modal",
        "dialog",
        "popup",
        "dropdown",
        "button",
        "field",
        "box",
        "section",
    }
)
# macOS /System/Applications bundle names that collide with common in-app
# navigation nouns ("go to home", "show the preview", "go to calendar",
# "show passwords", "show console"). Excluded from ambiguous navigation verbs
# (`show`, `go to`, `pull up`, `bring up`) unless suffixed with `app`/`application`
# or requested with an explicit app-switch verb (`switch to`, `launch`).
_AMBIGUOUS_NAV_APPS = _OPEN_UI_NOUNS | frozenset(
    {
        "home",
        "console",
        "preview",
        "messages",
        "contacts",
        "calendar",
        "passwords",
        "photos",
        "mail",
        "notes",
        "news",
        "tips",
        "apps",
        "games",
    }
)
_INSTALLED_APPS_TTL_S = 300.0
_installed_apps_cache: tuple[float, frozenset[str]] | None = None


def _installed_macos_apps() -> frozenset[str]:
    """Lowercased names of installed macOS `.app` bundles, cached for 5 minutes."""
    global _installed_apps_cache
    if sys.platform != "darwin":
        return frozenset()
    now = time.monotonic()
    cached = _installed_apps_cache
    if cached is not None and now - cached[0] < _INSTALLED_APPS_TTL_S:
        return cached[1]
    names: set[str] = set()
    for root in (
        "/Applications",
        "/System/Applications",
        os.path.expanduser("~/Applications"),
    ):
        try:
            with os.scandir(root) as it:
                for entry in it:
                    if entry.name.lower().endswith(".app"):
                        names.add(entry.name[:-4].strip().lower())
        except OSError:
            continue
    result = frozenset(names)
    _installed_apps_cache = (now, result)
    return result
# Browser app names as the clients report them (macOS localizedName, the
# Windows and Linux target's name), lowercased, without ".exe".
_BROWSER_NAMES = frozenset(
    {
        "chrome",
        "msedge",
        "edge",
        "arc",
        "orion",
        "zen",
        "zen browser",
        "duckduckgo",
        "librewolf",
        "waterfox",
        "floorp",
        "vivaldi",
        "sigmaos",
        "dia",
        "comet",
        "thorium",
        "yandex",
        "whale",
        "naver whale",
        "epiphany",
        "gnome web",
        "konqueror",
    }
)
# Families with channels and editions: "Google Chrome Canary", "Firefox
# Developer Edition", "Safari Technology Preview", "Microsoft Edge Beta".
_BROWSER_FAMILY = re.compile(
    r"^(?:google\s+chrome|chromium|microsoft\s+edge|mozilla\s+firefox|firefox|safari|brave(?:\s+browser)?|opera)"
    r"(?:\s.*)?$"
)


def is_browser(app: str | None) -> bool:
    """True when `app` (a reported or target app name) is a known web browser."""
    if not isinstance(app, str):
        return False
    name = re.sub(r"\.exe$", "", app.strip().lower()).strip()
    return name in _BROWSER_NAMES or bool(_BROWSER_FAMILY.match(name))


_CHROMIUM_NAMES = frozenset(
    {
        "chrome",
        "edge",
        "msedge",
        "arc",
        "vivaldi",
        "dia",
        "comet",
        "thorium",
        "yandex",
        "whale",
        "naver whale",
    }
)
_CHROMIUM_FAMILY = re.compile(r"^(?:google\s+chrome|chromium|microsoft\s+edge|brave(?:\s+browser)?|opera)(?:\s.*)?$")


def _is_chromium_browser(app: str | None) -> bool:
    if not isinstance(app, str):
        return False
    name = re.sub(r"\.exe$", "", app.strip().lower()).strip()
    return name in _CHROMIUM_NAMES or bool(_CHROMIUM_FAMILY.match(name))


def _is_finder(app: str | None) -> bool:
    if not isinstance(app, str):
        return False
    return app.strip().lower() in ("finder", "com.apple.finder")


def _shortcut_keys(name: str, platform: str | None, app: str | None = None) -> tuple[str, ...]:
    mac = resolve_platform(platform) == "macos"
    if name == "back":
        return ("cmd", "[") if mac else ("alt", "left")
    if name == "forward":
        return ("cmd", "]") if mac else ("alt", "right")
    if name == "history":
        return ("cmd", "y") if mac else ("control", "h")
    if name == "bookmarks":
        return ("cmd", "option", "b") if mac else ("control", "shift", "o")
    if name == "downloads":
        if not mac:
            return ("control", "j")
        if _is_chromium_browser(app):
            return ("cmd", "shift", "j")
        return ("cmd", "option", "l")
    if name == "reopen_tab":
        return ("cmd", "shift", "t") if mac else ("control", "shift", "t")
    if name == "redo":
        return ("cmd", "shift", "z") if mac else ("control", "y")
    key = {
        "find": "f",
        "reload": "r",
        "new_tab": "t",
        "close_tab": "w",
        "address_bar": "l",
        "undo": "z",
        "settings": ",",
        "copy": "c",
        "paste": "v",
        "select_all": "a",
        "save": "s",
    }[name]
    return ("cmd" if mac else "control", key)


_REPEAT = re.compile(
    r"^(?:(again|once\s+more|one\s+more\s+time|keep\s+going|keep\s+scrolling|scroll\s+more|more)"
    r"|((?:a\s+)?(?:little|tiny|bit|wee)(?:\s+bit)?\s+more))$",
    re.I,
)

# Media, volume, and brightness instant patterns (English + Spanish).
# Never matches bare "pause" so phrases like "pause the campaign" go to the planner.
_MEDIA_PLAY_PAUSE = re.compile(
    r"^(?:"
    r"(?:pause|play|resume|unpause)\s+(?:the\s+)?(?:music|spotify|audio|playback|song|track|apple\s+music|media|video)"
    r"|play[\s/-]+pause"
    r"|toggle\s+(?:the\s+)?(?:music|playback|play)"
    r"|pausa(?:r)?\s+(?:la\s+|el\s+)?(?:m[uú]sica|spotify|audio|reproducci[oó]n|canci[oó]n)"
    r"|(?:reproduc(?:e|ir)|reanuda(?:r)?|pon(?:er)?)\s+(?:la\s+)?(?:m[uú]sica|spotify)"
    r")$",
    re.I,
)
_MEDIA_NEXT = re.compile(
    r"^(?:"
    r"(?:next|skip)\s+(?:the\s+|this\s+)?(?:song|track)"
    r"|skip\s+(?:the\s+)?music"
    r"|siguiente\s+(?:canci[oó]n|pista|tema)"
    r"|(?:saltar|salta|pasar|pasa)\s+(?:la\s+)?(?:canci[oó]n|pista)"
    r")$",
    re.I,
)
_MEDIA_PREV = re.compile(
    r"^(?:"
    r"(?:previous|prev|last)\s+(?:song|track)"
    r"|go\s+back\s+(?:a\s+)?(?:song|track)"
    r"|(?:canci[oó]n|pista)\s+anterior"
    r"|anterior\s+(?:canci[oó]n|pista)"
    r")$",
    re.I,
)
_MEDIA_VOL_UP = re.compile(
    r"^(?:"
    r"(?:turn\s+(?:the\s+)?)?volume\s+up"
    r"|(?:turn\s+up|raise|increase)\s+(?:the\s+)?volume"
    r"|louder"
    r"|sub(?:e|ir)\s+(?:el\s+)?volumen"
    r"|m[aá]s\s+volumen"
    r")(?:\s+(?:by\s+)?(\d{1,2}))?$",
    re.I,
)
_MEDIA_VOL_DOWN = re.compile(
    r"^(?:"
    r"(?:turn\s+(?:the\s+)?)?volume\s+down"
    r"|(?:turn\s+down|lower|decrease)\s+(?:the\s+)?volume"
    r"|quieter"
    r"|baj(?:a|ar)\s+(?:el\s+)?volumen"
    r"|menos\s+volumen"
    r")(?:\s+(?:by\s+)?(\d{1,2}))?$",
    re.I,
)
_MEDIA_MUTE = re.compile(
    r"^(?:"
    r"(?:mute|unmute)(?:\s+(?:the\s+)?(?:audio|sound|volume|mac|computer))?"
    r"|silencia(?:r)?(?:\s+(?:el\s+)?(?:audio|sonido|volumen))?"
    r"|quitar\s+(?:el\s+)?silencio"
    r")$",
    re.I,
)
_MEDIA_BRIGHT_UP = re.compile(
    r"^(?:"
    r"(?:turn\s+(?:the\s+)?)?brightness\s+up"
    r"|(?:turn\s+up|raise|increase)\s+(?:the\s+)?brightness"
    r"|brighter"
    r"|sub(?:e|ir)\s+(?:el\s+)?brillo"
    r")(?:\s+(?:by\s+)?(\d{1,2}))?$",
    re.I,
)
_MEDIA_BRIGHT_DOWN = re.compile(
    r"^(?:"
    r"(?:turn\s+(?:the\s+)?)?brightness\s+down"
    r"|(?:turn\s+down|lower|decrease)\s+(?:the\s+)?brightness"
    r"|dimmer"
    r"|baj(?:a|ar)\s+(?:el\s+)?brillo"
    r")(?:\s+(?:by\s+)?(\d{1,2}))?$",
    re.I,
)

# Natural app-name aliases -> canonical macOS app name.
_APP_ALIASES: dict[str, str] = {
    "spotify premium": "Spotify",
    "chrome": "Google Chrome",
    "vs code": "Visual Studio Code",
    "vscode": "Visual Studio Code",
    "imessage": "Messages",
    "apple music": "Music",
    "system preferences": "System Settings",
    "iterm": "iTerm",
    "anti-gravity": "Antigravity",
    "anti gravity": "Antigravity",
}

_APP_SWITCH_VERB = re.compile(r"^(show|launch|switch\s+to|go\s+to|bring\s+up|pull\s+up)\s+(.+)$", re.I)
_EXPLICIT_SWITCH_VERB = re.compile(r"^(?:launch|switch\s+to)$", re.I)


def _media_count(raw: str | None, default: int) -> int | None:
    if raw is None:
        return default
    n = int(raw)
    return n if 1 <= n <= 10 else None


class InstantError(ValueError):
    """A matched command that cannot run here; the message is for the user."""


@dataclass(frozen=True)
class Intent:
    kind: str  # open | scroll | press | click | type | repeat | media
    text: str = ""  # open: the name; type: the text
    keys: tuple[str, ...] = ()
    dx: int = 0
    dy: int = 0
    button: str = "left"
    count: int = 1
    scale: float = 1.0  # repeat: 1 = again, 0.5 = a little more
    pages: float = 0.0  # scroll: signed pages (down > 0); plan() turns it into pixels of the frame
    action: str = ""  # media: play_pause | next | prev | vol_up | vol_down | mute | bright_up | bright_down


def _quoted(s: str) -> str | None:
    s = s.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\"'“":
        return s[1:-1]
    if len(s) >= 2 and s[0] == "“" and s[-1] == "”":
        return s[1:-1]
    return None


def match(
    text: str,
    *,
    last_scroll: tuple[float, int, int] | None = None,
    now: float | None = None,
    platform: str | None = None,
    app: str | None = None,
    running_apps: Iterable[str] | None = None,
) -> Intent | None:
    """The instant command `text` asks for, or None (send it to the model).

    `last_scroll` is (time, dx, dy) of the last scroll that ran in this
    session; "again" and "a little more" match only within 15 s of it.
    `platform` (session.create; None: the brain's own OS): zoom uses ctrl off macOS.
    `app` is the app input goes to (the target app, else the frontmost app
    the client reports; None: unknown). Find, back, forward, reload and new
    tab match only when it is a known browser (BROWSER_ONLY).
    """
    if not isinstance(text, str) or "\n" in text.strip() or len(text) > MAX_TYPE_CHARS + 16:
        return None
    # Do this before stripping sentence punctuation: a final dot or ! may
    # belong to the address. Keep multi-part requests on the planner path.
    request = _POLITE.sub("", text.strip())
    if please := _PLEASE_SUFFIX.search(request):
        request = request[: please.start()].rstrip().removesuffix(",")
    if match_open := re.fullmatch(r"open\s+(.+)", request, re.I):
        rest = match_open[1]
        quoted = _quoted(rest)
        if quoted is not None or not any(c.isspace() for c in rest):
            if link := instant_link(quoted or rest):
                return Intent("open", text=link)
    s = request.replace("’", "'").rstrip(" .!?").strip()
    if not s:
        return None
    low = s.lower()
    # Split the verb on any whitespace run, not just a literal space: pasted
    # or dictated text may carry a tab or nonbreaking space after the verb
    # ("press\tcmd+t"), which must not send the command to the model (#422).
    verb_match = re.match(r"^(\S+)(?:\s+(.*))?$", s, re.S)
    if verb_match is None:
        return None
    verb = verb_match.group(1).lower()
    rest = (verb_match.group(2) or "").strip()

    # Quoted words are text to act on, never a shortcut ("search 'undo'").
    if not any(q in s for q in "\"'“”‘«»"):
        m = _SHORTCUT.match(low.lstrip("¡¿").strip())
        if m and m.lastgroup:
            if m.lastgroup == "settings":
                if resolve_platform(platform) != "macos" or is_browser(app):
                    return None
                return Intent("press", keys=_shortcut_keys(m.lastgroup, platform, app=app))
            if m.lastgroup in BROWSER_ONLY and not is_browser(app):
                # "open Downloads" outside a browser still opens the Downloads folder.
                if m.lastgroup != "downloads" or verb != "open":
                    # Not here, and not as anything else either: "open the find
                    # bar" must not become `open "find bar"`.
                    return None
            else:
                return Intent("press", keys=_shortcut_keys(m.lastgroup, platform, app=app))

    if verb == "type" and rest:
        q = _quoted(rest)
        if q is not None:
            body = q
        else:
            # Unquoted: literal text only when it does not read like a task
            # ("type a reply to Anna" goes to the model; quote it to type it).
            body = rest
            if _ARTICLE.match(body) or _TASKY.search(body):
                return None
        if not body or len(body) > MAX_TYPE_CHARS or "\n" in body or not body.isprintable():
            return None
        return Intent("type", text=body)

    if verb == "open" and rest:
        name = re.sub(r"^(the|my)\s+", "", rest, flags=re.I).strip()
        had_explicit_suffix = False
        m_app = re.search(r"\s(app|application)$", name, flags=re.I)
        if m_app:
            had_explicit_suffix = True
            name = name[: m_app.start()].strip()
        m_folder = re.search(r"\sfolder$", name, flags=re.I)
        if m_folder:
            had_explicit_suffix = True
            name = name[: m_folder.start()].strip()
        low_name = name.lower()
        last_word = low_name.split()[-1] if low_name else ""
        if (
            not name
            or len(name) > MAX_OPEN_CHARS
            or len(name.split()) > 4
            or not _OPEN_NAME.match(name)
            or _ARTICLE.match(name)
            or _TASKY.search(name)
            or low_name in {"tab", "window", "it", "this", "that", "up", "a new tab", "new tab"}
            or (
                not had_explicit_suffix
                and (low_name in _OPEN_UI_NOUNS or last_word in _OPEN_UI_SUFFIXES)
                and low_name not in _APP_ALIASES
                and low_name not in _installed_macos_apps()
            )
        ):
            return None
        return Intent("open", text=_APP_ALIASES.get(low_name, name))

    m = _SCROLL_EDGE.match(low)
    if m:
        mac = resolve_platform(platform) == "macos"
        if mac and _is_finder(app):
            return None
        if m.group(1) == "top":
            return Intent("press", keys=("cmd", "up") if mac else ("control", "home"))
        return Intent("press", keys=("cmd", "down") if mac else ("control", "end"))

    m = _SCROLL.match(low)
    if m:
        sign = 1 if m.group(1) == "down" else -1
        notches = DEFAULT_NOTCHES
        if m.group(2):
            notches = int(m.group(2))
            if not 1 <= notches <= MAX_NOTCHES:
                return None
        elif m.group(3):
            word = m.group(3)
            notches = 8 if "lot" in word else DEFAULT_NOTCHES if word == "more" else 1
        return Intent("scroll", dy=sign * notches * NOTCH_PX)

    m = _PAGE_SCROLL.match(low)
    if m:
        sign = 1 if m.group(1) == "down" else -1
        if m.group(2):
            return Intent("scroll", pages=sign * 0.5)
        n = _NUM.get(m.group(3)) or int(m.group(3))
        if not 1 <= n <= MAX_PAGES:
            return None
        return Intent("scroll", pages=float(sign * n))

    m = _PAGE_KEY.match(low)
    if m:
        return Intent("scroll", pages=1.0 if m.group(1) == "down" else -1.0)

    if _ANOTHER_PAGE.match(low):
        if last_scroll is not None and now is not None:
            t, dx, dy = last_scroll
            if 0 <= now - t <= REPEAT_WINDOW_S and (dx or dy):
                return Intent("repeat", dx=dx, dy=dy)
        if low.startswith("another") and "page" not in low and "screen" not in low:
            return None  # a bare "another" means nothing without a scroll just before
        return Intent("scroll", pages=1.0)

    m = _TAB.match(low)
    if m:
        keys = ("control", "tab") if m.group(1) == "next" else ("control", "shift", "tab")
        return Intent("press", keys=keys)

    m = _ZOOM.match(low)
    if m:
        shortcut = "cmd" if resolve_platform(platform) == "macos" else "control"  # ctrl on Windows and Linux
        return Intent("press", keys=(shortcut, "=") if m.group(1) == "in" else (shortcut, "-"))

    if verb == "press" and rest:
        chord = re.sub(r"^(the\s+)", "", rest, flags=re.I)
        chord = re.sub(r"\s(key|keys)$", "", chord, flags=re.I).strip()
        words = chord.replace("+", " ").split()
        if not words or len(words) > 5:
            return None
        keys = parse_combo("+".join(words))
        if keys is None:
            return None
        return Intent("press", keys=tuple(keys))

    m = _CLICK.match(low)
    if m:
        modifier = m.group(1)
        if modifier == "double":
            return Intent("click", count=2)
        if modifier == "right":
            return Intent("click", button="right")
        return Intent("click")

    m = _REPEAT.match(low)
    if m and last_scroll is not None and now is not None:
        t, dx, dy = last_scroll
        if 0 <= now - t <= REPEAT_WINDOW_S and (dx or dy):
            return Intent("repeat", dx=dx, dy=dy, scale=0.5 if m.group(2) else 1.0)

    # Media, volume, and brightness commands (English + Spanish).
    if not any(q in s for q in "\"'“”‘«»"):
        low_clean = low.lstrip("¡¿").strip()
        if _MEDIA_PLAY_PAUSE.match(low_clean):
            return Intent("media", action="play_pause", count=1)
        if _MEDIA_NEXT.match(low_clean):
            return Intent("media", action="next", count=1)
        if _MEDIA_PREV.match(low_clean):
            return Intent("media", action="prev", count=1)
        if _MEDIA_MUTE.match(low_clean):
            return Intent("media", action="mute", count=1)
        if m := _MEDIA_VOL_UP.match(low_clean):
            if (cnt := _media_count(m.group(1), 2)) is not None:
                return Intent("media", action="vol_up", count=cnt)
            return None
        if m := _MEDIA_VOL_DOWN.match(low_clean):
            if (cnt := _media_count(m.group(1), 2)) is not None:
                return Intent("media", action="vol_down", count=cnt)
            return None
        if m := _MEDIA_BRIGHT_UP.match(low_clean):
            if (cnt := _media_count(m.group(1), 2)) is not None:
                return Intent("media", action="bright_up", count=cnt)
            return None
        if m := _MEDIA_BRIGHT_DOWN.match(low_clean):
            if (cnt := _media_count(m.group(1), 2)) is not None:
                return Intent("media", action="bright_down", count=cnt)
            return None

    # Non-"open" app switching phrasing ("show Spotify", "switch to Chrome",
    # "bring up Slack"): ONLY matches known installed apps, natural aliases, or
    # currently running apps so UI nouns ("show sidebar", "go to inbox") go to
    # the planner. Ambiguous system-app UI nouns ("home", "console", "preview",
    # "calendar", "passwords", ...) require an explicit app-switch verb
    # ("switch to", "launch") or an explicit "app"/"application" suffix so they
    # never hijack in-app navigation ("go to home", "show the preview").
    if m := _APP_SWITCH_VERB.match(s):
        switch_verb = m.group(1).strip()
        is_explicit_verb = bool(_EXPLICIT_SWITCH_VERB.match(switch_verb))
        name = re.sub(r"^(the|my)\s+", "", m.group(2).strip(), flags=re.I).strip()
        m_suffix = re.search(r"\s+(?:app|application)$", name, flags=re.I)
        had_explicit_suffix = m_suffix is not None
        if m_suffix is not None:
            name = name[: m_suffix.start()].strip()
        low_name = name.lower()
        if (
            name
            and len(name) <= MAX_OPEN_CHARS
            and len(name.split()) <= 4
            and _OPEN_NAME.match(name)
            and not _ARTICLE.match(name)
            and not _TASKY.search(name)
            and (is_explicit_verb or had_explicit_suffix or low_name not in _AMBIGUOUS_NAV_APPS)
        ):
            running_map = {a.strip().lower(): a.strip() for a in (running_apps or ()) if isinstance(a, str) and a.strip()}
            if low_name in _APP_ALIASES:
                return Intent("open", text=_APP_ALIASES[low_name])
            if low_name in running_map:
                return Intent("open", text=running_map[low_name])
            if low_name in _installed_macos_apps():
                return Intent("open", text=name)
    return None


def _scaled(v: int, k: float) -> int:
    """`v` times `k`, at least one 40 px line, same direction."""
    if not v:
        return 0
    return int(math.copysign(max(40, round(abs(v) * k)), v))


def plan(
    intent: Intent,
    width: int | None = None,
    height: int | None = None,
    pointer: tuple[int, int] | None = None,
) -> list[str]:
    """Command lines for `intent` on a frame of `width` x `height` pixels.

    `pointer` is the user's pointer in that frame's pixels, or None when it
    is unknown or outside the frame. Scrolls land at the pointer when known
    (the pointer then does not jump), else at the frame centre. A click
    needs the pointer. `open` and `media` need no screen frame.
    """
    k = intent.kind
    if k == "open":
        if error := link_error(intent.text):
            raise InstantError(error)
        if len(intent.text) > MAX_LINK_CHARS:
            raise InstantError(f"open address exceeds {MAX_LINK_CHARS} characters")
        return ["open " + quote(intent.text)]
    if k == "media":
        if intent.count > 1:
            return [f"media {intent.action} {intent.count}"]
        return [f"media {intent.action}"]
    if width is None or height is None or width <= 0 or height <= 0:
        raise InstantError("no screen frame yet")
    if pointer is not None and not (0 <= pointer[0] < width and 0 <= pointer[1] < height):
        pointer = None
    x, y = pointer if pointer is not None else (width // 2, height // 2)
    if k == "scroll":
        dy = intent.dy
        if intent.pages:
            dy = int(math.copysign(max(NOTCH_PX, round(abs(intent.pages) * height * PAGE_FRACTION)), intent.pages))
        return [f"scroll {x} {y} {intent.dx} {dy}"]
    if k == "repeat":
        return [f"scroll {x} {y} {_scaled(intent.dx, intent.scale)} {_scaled(intent.dy, intent.scale)}"]
    if k == "press":
        return ["press " + "+".join(intent.keys)]
    if k == "type":
        return ["type " + quote(intent.text)]
    if k == "click":
        if pointer is None:
            raise InstantError(
                "Point at what to click, then hold the talk keys and say “click”: "
                "the pointer is not over the screen Freefall sees."
            )
        if intent.count == 2:
            return [f"double {x} {y}"]
        return [f"click {x} {y}" + (" right" if intent.button == "right" else "")]
    raise InstantError(f"unknown instant command {k!r}")


def pointer_in_frame(gx: float, gy: float, frame, displays: dict) -> tuple[int, int] | None:
    """Global Quartz point -> pixels of `frame`, or None when outside it.

    A cropped frame (target-app capture) carries `region` [x, y, w, h] in
    global points; a whole-display frame maps through its display's origin
    and size from `session.create`.
    """
    if not (isinstance(gx, (int, float)) and isinstance(gy, (int, float)) and math.isfinite(gx) and math.isfinite(gy)):
        return None
    region = frame.meta.get("region")
    if isinstance(region, list) and len(region) == 4 and all(isinstance(v, (int, float)) for v in region):
        ox, oy, w_pt, h_pt = region
    else:
        d = displays.get(frame.meta.get("display"))
        if not d:
            return None
        try:
            ox, oy = float(d["origin"][0]), float(d["origin"][1])
            w_pt, h_pt = float(d["width_pt"]), float(d["height_pt"])
        except (KeyError, IndexError, TypeError, ValueError):
            return None
    if not (w_pt > 0 and h_pt > 0):
        return None
    lx, ly = gx - ox, gy - oy
    if not (0 <= lx < w_pt and 0 <= ly < h_pt):
        return None
    return int(lx * frame.width / w_pt), int(ly * frame.height / h_pt)
