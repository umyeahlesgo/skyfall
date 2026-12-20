"""Accessibility element tables from the client (`ax.elements`, PROTOCOL.md).

The client reads the target app's accessibility tree into a numbered table
(id, role, name, value, enabled, rect in the frame's pixels) and pushes it
when it changes. The planner gets it next to the screenshot and may act on an
element by id (`press #12`, `type #7 "Jev"`, `focus #3`) instead of guessing
pixels. The client re-reads the element before acting and refuses with
`stale_target` when its role, name or frame changed since the table.

Privacy: tables are accepted only from a client that limits capture and input
to one target app; the client reads only that app's process. Elements whose
centre is outside the frame are dropped here as well, so nothing the
screenshot does not show reaches a model through the table.
"""

from __future__ import annotations

import asyncio
import functools
import io
import time
import unicodedata
from collections.abc import Iterator
from dataclasses import dataclass, field
from typing import Any

from .commands import element_name, element_role, quote
from .types import Frame

MAX_ELEMENTS = 150  # what the prompt may carry; the client sends at most this many
PROMPT_MAX_ELEMENTS = 80  # capped subset formatted into the planner prompt / SoM overlay
MAX_WIRE_ELEMENTS = 300  # a table longer than this is refused outright
MAX_TEXT = 200
PROMPT_VALUE_CHARS = 60
# help: the AX help text (tooltip); ancestor: the nearest named ancestor of an
# element without a name of its own; dialog: the title and text of the dialog,
# sheet or alert around it. The safety gate reads all three.
TEXT_KEYS = ("title", "label", "placeholder", "id", "value", "help", "ancestor", "dialog")
ACTIONABLE = {
    "AXButton",
    "AXCheckBox",
    "AXRadioButton",
    "AXMenuItem",
    "AXMenuButton",
    "AXPopUpButton",
    "AXLink",
    "AXDisclosureTriangle",
    "AXTab",
    "AXTextField",
    "AXTextArea",
    "AXSearchField",
    "AXComboBox",
    "AXCell",
    "AXRow",
    "AXSlider",
    "AXIncrementor",
    "AXColorWell",
}


def _printable_chars(text: str) -> Iterator[str]:
    for ch in text:
        if ch.isprintable():
            yield ch
        elif unicodedata.category(ch) != "Cf":
            yield " "


def _clean_text(v: Any) -> str | None:
    """One line of printable text, capped; None when empty or not a string.
    Format characters (zero-width space and joiners, soft hyphen, direction
    marks) are dropped rather than spaced, so "Se\u200bnd" reads as Send for
    the safety gate instead of "Se nd"."""
    if not isinstance(v, str):
        return None
    # Format characters are never printable. A printable label still needs
    # its spaces collapsed before applying the length cap.
    if not v.isprintable():
        v = "".join(_printable_chars(v))
    return " ".join(v.split())[:MAX_TEXT] or None


def _int(v: Any) -> int | None:
    return v if type(v) is int and -(2**31) <= v < 2**31 else None


@dataclass
class ElementTable:
    table: str  # the client's id for this table; element commands carry it back
    frame_seq: int
    width: int  # the frame size the rects are in
    height: int
    elements: dict[int, dict]
    truncated: bool = False
    t: float = field(default_factory=time.monotonic)

    def get(self, n: int) -> dict | None:
        return self.elements.get(n)

    def __len__(self) -> int:
        return len(self.elements)

    def fits(self, width: int, height: int) -> bool:
        return (self.width, self.height) == (width, height)

    def ranked_items(self, limit: int = PROMPT_MAX_ELEMENTS) -> list[tuple[int, dict]]:
        """Top `limit` elements prioritizing enabled ACTIONABLE roles, then
        disabled ACTIONABLE roles, then other roles (preserving order within
        each tier, and preserving original order when everything already fits)."""
        items = list(self.elements.items())
        if len(items) <= limit:
            return items

        def _rank(pair: tuple[int, dict]) -> int:
            el = pair[1]
            actionable = el.get("role") in ACTIONABLE
            enabled = el.get("enabled") is not False
            if actionable and enabled:
                return 0
            if actionable:
                return 1
            return 2

        return sorted(items, key=_rank)[:limit]

    def lines(self, space: str = "pixels", limit: int = PROMPT_MAX_ELEMENTS) -> list[str]:
        """Compact prompt lines: `#2 button "Search" @734,144`.

        The point is the element's centre in the coordinate space the model
        writes (pixels or the 0-1000 grid), so it can match ids to the image.
        """
        out = []
        for n, el in self.ranked_items(limit):
            cx, cy = el["x"] + el["w"] // 2, el["y"] + el["h"] // 2
            if space == "norm1000":
                cx, cy = round(cx * 1000 / max(1, self.width)), round(cy * 1000 / max(1, self.height))
            name = element_name(el)
            line = f"#{n} {element_role(el)}"
            if name:
                line += " " + quote(name[:PROMPT_VALUE_CHARS])
            value = el.get("value")
            if value and value != name:
                line += " = " + quote(value[:PROMPT_VALUE_CHARS])
            if el.get("enabled") is False:
                line += " (disabled)"
            out.append(f"{line} @{cx},{cy}")
        return out

    def state_text(self, limit: int = 40) -> str:
        """Names and values for a decision question ("App state ...")."""
        parts = []
        for el in list(self.elements.values())[:limit]:
            name, value = element_name(el), el.get("value")
            if not (name or value):
                continue
            s = f"{element_role(el)} {quote(name[:40])}" if name else element_role(el)
            if value and value != name:
                s += f" = {quote(value[:PROMPT_VALUE_CHARS])}"
            parts.append(s)
        return "; ".join(parts)


def parse_table(data: dict) -> ElementTable:
    """Validate an `ax.elements` payload. Raises ValueError when malformed.

    Keeps elements whose centre lies inside the frame and caps the table at
    MAX_ELEMENTS in the client's order (actionable and enabled first).
    """
    table, seq, frame, els = data.get("table"), data.get("frame_seq"), data.get("frame"), data.get("elements")
    if not (isinstance(table, str) and 0 < len(table) <= 64 and table.isprintable()):
        raise ValueError("invalid element table id")
    if _int(seq) is None or seq < 0:
        raise ValueError("invalid element table frame_seq")
    if not (isinstance(frame, list) and len(frame) == 2 and all(_int(v) is not None and v > 0 for v in frame)):
        raise ValueError("invalid element table frame size")
    if not isinstance(els, list) or len(els) > MAX_WIRE_ELEMENTS:
        raise ValueError("invalid or oversized element list")
    w, h = frame
    out: dict[int, dict] = {}
    for e in els:
        if not isinstance(e, dict):
            raise ValueError("invalid element")
        n, role = _int(e.get("n")), _clean_text(e.get("role"))
        box = [_int(e.get(k)) for k in ("x", "y", "w", "h")]
        if n is None or n < 1 or role is None or None in box or n in out:
            raise ValueError("invalid element")
        x, y, ew, eh = box
        if ew <= 0 or eh <= 0 or not (0 <= x + ew // 2 < w and 0 <= y + eh // 2 < h):
            continue  # not on the frame: the model cannot see it, so it does not get it
        el: dict[str, Any] = {"role": role[:64], "x": x, "y": y, "w": ew, "h": eh}
        subrole = _clean_text(e.get("subrole"))
        if subrole:
            el["subrole"] = subrole[:64]
        for k in TEXT_KEYS:
            v = _clean_text(e.get(k))
            if v:
                el[k] = v
        if e.get("enabled") is False:
            el["enabled"] = False
        out[n] = el
        if len(out) >= MAX_ELEMENTS:
            break
    capped = len(out) >= MAX_ELEMENTS and len(els) > len(out)
    return ElementTable(table, seq, w, h, out, truncated=data.get("truncated") is True or capped)


class ElementStore:
    """The newest table from the client, and a way to wait for one that
    matches a frame (the client reads AX right after it sends the frame)."""

    def __init__(self) -> None:
        self.latest: ElementTable | None = None
        self._changed = asyncio.Event()  # frame updates, including unchanged tables
        self._replaced = asyncio.Event()  # Live lookups wait for new contents only
        self.received = 0

    def put(self, table: ElementTable) -> None:
        self.latest = table
        self.received += 1
        self._changed.set()
        self._replaced.set()

    def receive(self, data: dict) -> None:
        """An `ax.elements` payload: a full table, or `unchanged: true` saying
        the table it names still holds for a newer frame."""
        if data.get("unchanged") is True:
            t, seq, frame = self.latest, data.get("frame_seq"), data.get("frame")
            if (
                t is not None
                and data.get("table") == t.table
                and _int(seq) is not None
                and frame == [t.width, t.height]
            ):
                t.frame_seq = max(t.frame_seq, seq)
                self.received += 1
                self._changed.set()
            return
        self.put(parse_table(data))

    def clear(self) -> None:
        self.latest = None

    def for_frame(self, width: int, height: int) -> ElementTable | None:
        t = self.latest
        return t if t is not None and t.fits(width, height) else None

    async def next_table(self, previous: ElementTable | None) -> ElementTable:
        """Wait for new contents. An `unchanged` update only advances frame_seq."""
        while self.latest is None or self.latest is previous:
            self._replaced.clear()
            await self._replaced.wait()
        return self.latest

    async def wait_for(self, seq: int, width: int, height: int, timeout: float = 0.12) -> ElementTable | None:
        """The newest table for this frame size, waiting (bounded) for one
        read at or after frame `seq` when the newest is older."""
        loop = asyncio.get_running_loop()
        end = loop.time() + timeout
        while True:
            t = self.latest
            if t is not None and t.frame_seq >= seq:
                break
            left = end - loop.time()
            if left <= 0 or self.received == 0:
                break
            self._changed.clear()
            try:
                await asyncio.wait_for(self._changed.wait(), left)
            except TimeoutError:
                break
        return self.for_frame(width, height)


@functools.lru_cache(maxsize=1)
def _som_font():
    from PIL import ImageFont

    for path in (
        "/System/Library/Fonts/Menlo.ttc",
        "/System/Library/Fonts/Helvetica.ttc",
        "/System/Library/Fonts/SFNS.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    ):
        try:
            return ImageFont.truetype(path, 11)
        except OSError:
            continue
    return ImageFont.load_default()


def annotate_som(
    frame: Frame,
    table: ElementTable,
    *,
    limit: int = PROMPT_MAX_ELEMENTS,
    quality: int = 60,
) -> Frame:
    """Draw non-overlapping high-contrast `#N` Set-of-Mark badges on a copy of
    `frame`'s JPEG. Never mutates `frame.jpeg`; fails soft to `frame` on decode
    error, size mismatch, or empty table."""
    if not frame.jpeg or not table or not table.elements or not table.fits(frame.width, frame.height):
        return frame
    from PIL import Image, ImageDraw

    try:
        with Image.open(io.BytesIO(frame.jpeg)) as src:
            img = src.convert("RGB")
    except Exception:
        return frame

    w, h = img.size
    if w <= 0 or h <= 0 or not table.fits(w, h):
        return frame

    items = table.ranked_items(limit)
    # Place actionable enabled badges first so they win any overlap conflict.
    ordered = sorted(
        items,
        key=lambda pair: (
            0
            if pair[1].get("role") in ACTIONABLE and pair[1].get("enabled") is not False
            else (1 if pair[1].get("role") in ACTIONABLE else 2)
        ),
    )

    draw = ImageDraw.Draw(img)
    font = _som_font()
    placed: list[tuple[int, int, int, int]] = []
    pad_x, pad_y = 3, 1

    for n, el in ordered:
        label = f"#{n}"
        bbox = draw.textbbox((0, 0), label, font=font)
        tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
        bw, bh = tw + 2 * pad_x, th + 2 * pad_y
        if bw >= w or bh >= h:
            continue
        ex, ey, ew, eh = el["x"], el["y"], el["w"], el["h"]
        interior = (
            (ex, ey),
            (ex + ew - bw, ey),
            (ex, ey + eh - bh),
            (ex + (ew - bw) // 2, ey + (eh - bh) // 2),
        )
        exterior = (
            (ex, ey - bh - 1),
            (ex - bw - 1, ey),
            (ex + ew + 1, ey),
        )
        chosen: tuple[int, int, int, int] | None = None
        if ew < bw * 2 or eh < bh * 2:
            for cx, cy in exterior:
                if not (0 <= cx <= w - bw and 0 <= cy <= h - bh):
                    continue
                x1, y1, x2, y2 = cx, cy, cx + bw, cy + bh
                if not any(not (x2 <= px1 or x1 >= px2 or y2 <= py1 or y1 >= py2) for px1, py1, px2, py2 in placed):
                    chosen = (x1, y1, x2, y2)
                    break
        if chosen is None:
            for cx, cy in interior:
                x1 = max(0, min(w - bw, cx))
                y1 = max(0, min(h - bh, cy))
                x2, y2 = x1 + bw, y1 + bh
                if not any(not (x2 <= px1 or x1 >= px2 or y2 <= py1 or y1 >= py2) for px1, py1, px2, py2 in placed):
                    chosen = (x1, y1, x2, y2)
                    break
        if chosen is None:
            continue
        placed.append(chosen)
        x1, y1, x2, y2 = chosen
        draw.rectangle([x1, y1, x2, y2], fill=(16, 16, 16), outline=(255, 215, 0), width=1)
        draw.text((x1 + pad_x - bbox[0], y1 + pad_y - bbox[1]), label, fill=(255, 255, 255), font=font)

    if not placed:
        return frame

    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=quality)
    return Frame(
        jpeg=buf.getvalue(),
        width=frame.width,
        height=frame.height,
        t=frame.t,
        seq=frame.seq,
        display=frame.display,
        changed=frame.changed,
        diff=frame.diff,
        label=frame.label,
        meta=dict(frame.meta),
    )
