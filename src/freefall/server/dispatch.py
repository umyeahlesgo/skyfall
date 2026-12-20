"""Per-run bridge from the streaming planner to an acknowledging client."""

import asyncio
import base64
import json
import math
import re
import time
import uuid
from contextlib import suppress
from io import BytesIO

from PIL import Image, ImageChops
from .. import draw
from ..act.keys import normalize_key
from ..act.quartz import DryRunBackend
from ..act.executor import Executor, ExecResult
from ..brain.loop import STOPPED_BEFORE_SEND, TEXT_ROLES, Brain
from ..clock import ActionTiming
from ..commands import (
    COORD_VERBS,
    ELEMENT_REF_VERBS,
    GUIDE_VERBS,
    MUTATING,
    NAME_KEYS,
    Command,
    command_element,
    describe_command,
    element_dialog,
    element_name,
    element_names,
    parse_line,
)
from ..decide.local import readings
from ..elements import _clean_text, _printable_chars
from ..instant import is_browser
from ..redact import MARK, redact
from ..safety.gate import (
    CHORD_MODIFIERS,
    MODIFIER_KEYS,
    SENSITIVE_FIELD,
    TEXT_VERBS,
    SafetyGate,
    Verdict,
    has_line_break,
    typed_key,
)
from ..tasks.routines import Recording

FOCUS_REPORT_LAG_S = 1.2  # a client.state this long after a focus move reflects it


def _cmd_serial(cmd_id) -> int:
    """c_000000000012 -> 12; 0 for anything else (no command run yet)."""
    if isinstance(cmd_id, str) and cmd_id.startswith("c_") and cmd_id[2:].isdigit() and len(cmd_id) <= 24:
        return int(cmd_id[2:])
    return 0


MESSAGING_SURFACES: tuple[str, ...] = (
    "messages",
    "whatsapp",
    "slack",
    "discord",
    "telegram",
    "signal",
    "messenger",
    "instagram",
    "x.com",
    "twitter",
    "clickup",
    "gmail",
    "mail",
)

_PAN_RE = re.compile(r"(?<!\d)\d(?:[ -]?\d){12,18}(?!\d)")

_CREDENTIAL_RE = re.compile(
    r"\b(?:"
    r"passwords?|passwds?|passcodes?|passphrases?|credentials?|log(?:s|ging)?[\s-]*ins?|logins?|logons?|"
    r"sign(?:s|ing)?[\s-]*ins?|signins?|otps?|2fa|mfa|two[\s-]*factor|one[\s-]*time|pins?|secrets?|tokens?|"
    r"(?:api|secret|private)[\s-]*keys?|auth(?:enticat\w*|oriz\w*)?|cvv|cvc|csc|cvn|ssn|social[\s-]*security|"
    r"seed[\s-]*phrases?|recovery[\s-]*(?:phrases?|codes?|keys?)|mnemonics?|wallets?|"
    r"verification[\s-]*codes?|security[\s-]*codes?|axsecuretextfield|secure[\s-]*text|"
    r"contrase[nñ]as?|iniciar\s+sesi[oó]n|mots?\s+de\s+passe|se\s+connecter|connectez[\s-]*vous|connexion|"
    r"passw[oö]rt(?:er)?|kennw[oö]rt(?:er)?|anmelden|anmeldung|einloggen|senhas?|"
    r"парол[ьияе]\w*|войти|войдите|вход|"
    r"wachtwoord|has[lł]o|[sş]ifre|l[oö]senord|salasana|heslo|jelsz[oó]|m[aậ]t\s+kh[aẩ]u"
    r")\b"
    r"|كلمة\s+المرور|كلمات\s+المرور|كلمة\s+السر|تسجيل\s+الدخول"
    r"|पासवर्ड|लॉग\s*इन|लॉगिन|साइन\s*इन"
    r"|密码|密碼|登录|登入"
    r"|パスワード|ログイン|サインイン"
    r"|비밀번호|암호(?!화)|로그인",
    re.I,
)
_PAY_RE = re.compile(
    r"\b(?:"
    r"pay(?:s|ing)?|payments?|buy(?:s|ing)?|purchas(?:e|es|ing)|check[\s-]*outs?|checkouts?|"
    r"plac(?:e|es|ing)\s+(?:an?\s+|the\s+|your\s+)?orders?|order\s+now|"
    r"wir(?:e|es|ing)|transfer(?:s|ring)?|billing|subscrib(?:e|es|ing)|subscriptions?|"
    r"unsubscrib(?:e|es|ing)|charg(?:e|es|ing)|credit[\s-]*cards?|debit[\s-]*cards?|iban|"
    r"routing[\s-]*numbers?|bank[\s-]*accounts?|"
    r"cancel(?:s|ing|ling)?\s+(?:my\s+|the\s+|your\s+)?(?:subscriptions?|memberships?|plans?|orders?)|"
    r"pag(?:a|ar|ando|os?|ue)|pagamentos?|compr(?:a|ar|ando|e)|transfier(?:e|a)|transferir|transfira|"
    r"realizar\s+pedido|darse\s+de\s+baja|darme\s+de\s+baja|cancelar\s+(?:la\s+)?suscripci[oó]n|"
    r"pai(?:e|ement|ements)|pay(?:e|er|ez|ant)|ach[eè]t(?:e|er|ez)|achat|transf[eè]r(?:e|er)|virement|"
    r"commander|valider\s+la\s+commande|(?:se\s+)?d[eé]sabonner|d[eé]sabonnez[\s-]*vous|(?:se\s+)?d[eé]sinscrire|"
    r"(?:be)?zahl(?:e|en|ung|ungen)|kauf(?:e|en|t)?|[uü]berweis(?:e|en)|(?:zahlungspflichtig\s+)?bestellen|"
    r"abbestellen|finalizar\s+compra|cancelar\s+inscri[cç][aã]o|"
    r"оплат[аиы]\w*|оплачиваю|купи(?:ть|те)?|покупк[аи]|переве(?:ди|сти)|заказать|оформить\s+заказ|"
    r"отпис(?:аться|итесь|ка)"
    r")\b"
    r"|اشتر|ادفع|دفع|شراء|حوالة|تحويل\s+(?:الأموال|الاموال|المبلغ|مالي)|[إا]لغاء\s+الاشتراك"
    r"|खरीद|भुगतान|सदस्यता\s+रद्द|अनसब्सक्राइब|ऑर्डर\s+करें"
    r"|购买|購買|付款|支付|转账|轉帳|退订|取消订阅|取消訂閱|下单"
    r"|購入|支払|送金|配信停止|購読解除|登録解除|注文(?:する|を?確定)"
    r"|구매|구입|결제|송금|구독\s*취소|수신\s*거부|주문(?:하|\s*확정)",
    re.I,
)
_DELETE_RE = re.compile(
    r"\b(?:"
    r"delet(?:e|es|ing|ions?)|trash(?:es|ing)?|empty(?:ing)?\s+(?:the\s+)?trash|"
    r"remov(?:e|es|ing|als?)|eras(?:e|es|ing|ures?)|wip(?:e|es|ing)|destroy(?:s|ing)?|"
    r"drops?(?:\s+table)?|uninstall(?:s|ing)?|format(?:s|ting)?|purg(?:e|es|ing)|permanently|rm\s+-rf|"
    r"cancel(?:s|ing|ling)?\s+(?:my\s+|the\s+|your\s+)?account|"
    r"elimin(?:a|ar|ando|aci[oó]n)|borr(?:a|ar|ando)|suprim(?:e|ir|iendo)|"
    r"supprim(?:e|er|ez|ant)|suppression|effac(?:e|er|ez)|retirer|"
    r"l[oö]sch(?:e|en|t|ung)|entfern(?:e|en)|"
    r"apag(?:ue|ar|ando)|exclu(?:a|ir|indo|s[aã]o)|remov(?:er|endo)|"
    r"удал(?:и|ить|ение|ения|яю|ять|яет|ите)|стереть"
    r")\b"
    r"|احذف|امسح|حذف|[إا]زالة"
    r"|हटा|मिटा|डिलीट"
    r"|删除|刪除|移除|清空回收站|清空废纸篓"
    r"|削除|消去"
    r"|삭제(?:하)?|지우기|제거|탈퇴",
    re.I,
)
_SEND_RE = re.compile(
    r"\b(?:"
    r"send(?:s|ing)?|sent|resend(?:s|ing)?|messaging|submit(?:s|ting)?|submissions?|"
    r"post(?:s|ing)?|repl(?:y|ies|ying)|forward(?:s|ing)?|publish(?:es|ing)?|tweet(?:s|ing)?|email|mail|"
    r"env[ií](?:a|ar|ando|e|os?)|mand(?:a|ar)|public(?:a|ar|que)|"
    r"envoi(?:e|s)?|envoy(?:er|ez|ant)|soumett(?:re|ez)|publi(?:e|er|ez)|"
    r"send(?:e|en|et)|schick(?:e|en)?|absenden|abschicken|versend(?:e|en)|verschicken|einreichen|ver[oö]ffentlich(?:e|en)|"
    r"отправ(?:ь|ить|ка|ки|ляю|лять|ляет|ьте)|опублик(?:уй|овать)"
    r")\b"
    r"|أرسل|ارسل|إرسال|ارسال|نشر|انشر|يرسل|ترسل"
    r"|भेज|सबमिट|जमा\s+करें"
    r"|发送|發送|发布|提交"
    r"|送信|送って|投稿|提出"
    r"|보내|전송|게시|제출|보냈|보낼|송신",
    re.I,
)


def _scrub_preview(v, *, limit: int = 280) -> str | None:
    """Clean, redact secrets/tokens and credit-card PANs, then cap to `limit`."""
    if not isinstance(v, str):
        return None
    if not v.isprintable():
        v = "".join(_printable_chars(v))
    s = " ".join(v.split())
    if not s:
        return None
    s = redact(s)
    s = _PAN_RE.sub(MARK, s)
    return s[:limit].strip() or None


def _fresh_ax_focus(session) -> dict | None:
    """Client-reported `ax_focus` only when fresh after the last focus move."""
    if getattr(session, "state_t", 0.0) < getattr(session, "focus_moved_t", 0.0) + FOCUS_REPORT_LAG_S:
        return None
    f = session.state.get("ax_focus")
    if not isinstance(f, dict):
        return None
    after = _cmd_serial(f.get("after_cmd"))
    if after < getattr(session, "focus_moved_serial", 0) or after > getattr(session, "serial", 0):
        return None
    if not _clean_text(f.get("role")):
        return None
    return f


def _is_verified_search_focus(session) -> bool:
    f = _fresh_ax_focus(session)
    if not isinstance(f, dict):
        return False
    return _clean_text(f.get("role")) == "AXSearchField"


def _matches_messaging_surface(value: str | None) -> bool:
    if not isinstance(value, str):
        return False
    s = value.strip().lower()
    if not s:
        return False
    for surface in MESSAGING_SURFACES:
        if surface == "x.com":
            if s == "x.com" or s.endswith(".x.com"):
                return True
        elif re.search(rf"(?:^|[^a-z0-9]){re.escape(surface)}(?:$|[^a-z0-9])", s):
            return True
    return False


def _active_cdp_tab(session) -> dict | None:
    app = getattr(session, "target_app", None) or session.state.get("frontmost_app")
    if not is_browser(app):
        return None
    tabs = session.state.get("cdp_tabs")
    if not isinstance(tabs, list):
        return None
    for tab in tabs:
        if isinstance(tab, dict) and tab.get("active") is True:
            return tab
    return None


def _active_tab_sig(session) -> tuple[str | None, str | None] | None:
    tab = _active_cdp_tab(session)
    if not isinstance(tab, dict):
        return None
    return (tab.get("host"), tab.get("title"))


def _is_messaging_surface(session) -> bool:
    if _matches_messaging_surface(getattr(session, "target_app", None)):
        return True
    if _matches_messaging_surface(session.state.get("frontmost_app")):
        return True
    tab = _active_cdp_tab(session)
    if tab and _matches_messaging_surface(tab.get("host")):
        return True
    return False


def _is_sensitive_field(cmd: Command, session) -> bool:
    el = command_element(cmd)
    if isinstance(el, dict):
        role = str(el.get("role") or "")
        subrole = str(el.get("subrole") or "")
        if "secure" in f"{role} {subrole}".lower():
            return True
        for name in element_names(el):
            if any(SENSITIVE_FIELD.search(r.replace("_", " ")) for r in readings(name)):
                return True
        dialog = element_dialog(el)
        if dialog and any(SENSITIVE_FIELD.search(r.replace("_", " ")) for r in readings(dialog)):
            return True
    ax_focus = session.state.get("ax_focus")
    if isinstance(ax_focus, dict):
        role = str(ax_focus.get("role") or "")
        subrole = str(ax_focus.get("subrole") or "")
        if "secure" in f"{role} {subrole}".lower():
            return True
        for field in ("title", "context"):
            val = ax_focus.get(field)
            if isinstance(val, str) and val.strip():
                if any(SENSITIVE_FIELD.search(r.replace("_", " ")) for r in readings(val)):
                    return True
    return False


def _is_text_or_secure_focus(cmd: Command, session) -> bool:
    el = command_element(cmd)
    if isinstance(el, dict):
        role = _clean_text(el.get("role")) or ""
        subrole = _clean_text(el.get("subrole")) or ""
        if role in TEXT_ROLES or "secure" in f"{role} {subrole}".lower():
            return True
    ax_focus = session.state.get("ax_focus")
    if isinstance(ax_focus, dict):
        role = _clean_text(ax_focus.get("role")) or ""
        subrole = _clean_text(ax_focus.get("subrole")) or ""
        if role in TEXT_ROLES or "secure" in f"{role} {subrole}".lower():
            return True
    return False


def _focus_confirmed_non_sensitive(cmd: Command, session) -> bool:
    """True only when typing target is positively confirmed to be a non-secure
    text input field (never unknown or stale)."""
    if _is_sensitive_field(cmd, session):
        return False
    if cmd.verb == "el_type":
        el = cmd.args.get("element")
        if not isinstance(el, dict):
            return False
        role = _clean_text(el.get("role")) or ""
        subrole = _clean_text(el.get("subrole")) or ""
        return role in TEXT_ROLES and "secure" not in f"{role} {subrole}".lower()
    if cmd.verb == "type":
        f = _fresh_ax_focus(session)
        if not isinstance(f, dict):
            return False
        role = _clean_text(f.get("role")) or ""
        subrole = _clean_text(f.get("subrole")) or ""
        return role in TEXT_ROLES and "secure" not in f"{role} {subrole}".lower()
    return False


def _update_draft_text(cmd: Command, session) -> None:
    if cmd.verb in ("open", "tab"):
        session._last_draft_text = ""
        return
    if cmd.verb in ("type", "el_type"):
        if _is_sensitive_field(cmd, session) or not _is_messaging_surface(session):
            session._last_draft_text = ""
            return
        if _focus_confirmed_non_sensitive(cmd, session):
            draft = _scrub_preview(cmd.args.get("text"), limit=280)
            if draft:
                session._last_draft_text = draft
        else:
            session._last_draft_text = ""


def _norm_chord_key(k: str) -> str:
    n = normalize_key(k) or k.strip().lower()
    return n.removeprefix("right") if n.startswith("right") and n != "right" else n


_HIGH_STAKES_BILLING_RE = re.compile(
    r"\b(?:"
    r"cancel\s+(?:subscription|plan|membership|order|billing|trial)|"
    r"confirm\s+cancellation|"
    r"end\s+(?:subscription|membership|plan)|"
    r"delete\s+(?:account|workspace|organization)|"
    r"close\s+account|"
    r"place\s+order|complete\s+purchase|confirm\s+payment|pay\s+now|buy\s+now|checkout|subscribe\s+now"
    r")\b",
    re.I,
)


def _high_stakes_billing_label(cmd: Command, session) -> str | None:
    """Return the matched high-stakes billing/subscription/account label when
    `cmd` is clicking/pressing a subscription-cancel, checkout, or delete-account control."""
    if cmd.verb not in ("click", "double", "press"):
        return None
    candidates: list[str] = []
    live_lbl = getattr(session, "_live_target_label", "")
    if isinstance(live_lbl, str) and live_lbl.strip():
        candidates.append(live_lbl.strip())
    el = cmd.args.get("element")
    if isinstance(el, dict):
        name = element_name(el)
        if name:
            candidates.append(name)
    for text in candidates:
        m = _HIGH_STAKES_BILLING_RE.search(text)
        if m:
            return m.group(0)
    return None


def _is_quit_chord(cmd: Command, keys: set[str] | None = None) -> bool:
    if keys is None:
        if cmd.verb != "press":
            return False
        raw_keys = cmd.args.get("keys") or ()
    else:
        raw_keys = keys
    norm = {_norm_chord_key(k) for k in raw_keys if isinstance(k, str)}
    return {"cmd", "q"} <= norm or {"option", "f4"} <= norm


def _classify_confirm_category(cmd: Command, verdict: Verdict, session, keys: set[str] | None = None) -> str:
    if verdict.reason == "quits application" or _is_quit_chord(cmd, keys):
        return "quit"
    if verdict.reason.startswith("high-stakes billing/account action") or _high_stakes_billing_label(cmd, session):
        return "pay"
    parts: list[str] = []
    if verdict.reason:
        parts.append(verdict.reason)
    # Never classify typed draft words (e.g. `type "Send more issues"`) as a
    # send/pay/delete action based on the typed text itself; only inspect the
    # command description for non-typing verbs.
    if cmd.verb not in ("type", "el_type"):
        desc = describe_command(cmd)
        if desc:
            parts.append(desc)
    el = command_element(cmd)
    if isinstance(el, dict):
        for k in ("role", "subrole"):
            v = el.get(k)
            if isinstance(v, str) and v.strip():
                parts.append(v)
        parts.extend(element_names(el))
        dialog = element_dialog(el)
        if dialog:
            parts.append(dialog)
    ax_focus = session.state.get("ax_focus")
    if isinstance(ax_focus, dict):
        for field in ("role", "title", "context"):
            val = ax_focus.get(field)
            if isinstance(val, str) and val.strip():
                parts.append(val)

    raw = " ".join(parts)
    variants = [r.replace("_", " ") for r in readings(raw)] if raw else []

    if (cmd.verb in ("type", "el_type") or _is_text_or_secure_focus(cmd, session)) and _is_sensitive_field(cmd, session):
        return "credential"
    for v in variants:
        if _CREDENTIAL_RE.search(v):
            return "credential"
    for v in variants:
        if _PAY_RE.search(v):
            return "pay"
    for v in variants:
        if _DELETE_RE.search(v):
            return "delete"
    for v in variants:
        # Check SENSITIVE_FIELD across all element/dialog/focus names while avoiding
        # misclassifying an explicit "Send Email" button as a credential input.
        cleaned_v = re.sub(r"\be?mail\b", " ", v)
        if SENSITIVE_FIELD.search(cleaned_v):
            return "credential"
    for v in variants:
        if _SEND_RE.search(v):
            return "send"
    if verdict.reason == "sends message on Return in messaging app":
        return "send"
    return "other"


def _confirm_metadata(
    cmd: Command, verdict: Verdict, session, keys: set[str] | None = None
) -> tuple[str, str | None, str | None, str | None]:
    category = _classify_confirm_category(cmd, verdict, session, keys=keys)
    raw_app = getattr(session, "target_app", None) or session.state.get("frontmost_app")
    app_name = (_clean_text(raw_app) or "")[:128] or None

    recipient = None
    if category == "send":
        tab = _active_cdp_tab(session)
        if tab and isinstance(tab.get("title"), str):
            recipient = _scrub_preview(tab.get("title"), limit=60)
        if recipient is None:
            ax_focus = session.state.get("ax_focus")
            if isinstance(ax_focus, dict) and "secure" not in str(ax_focus.get("role") or "").lower():
                raw_rec = ax_focus.get("context") or ax_focus.get("title")
                if isinstance(raw_rec, str):
                    recipient = _scrub_preview(raw_rec, limit=60)

    preview_text = None
    if category == "send":
        draft = getattr(session, "_last_draft_text", "")
        if isinstance(draft, str) and draft.strip():
            preview_text = _scrub_preview(draft, limit=280)
    if preview_text is None and cmd.verb in ("type", "el_type") and _focus_confirmed_non_sensitive(cmd, session):
        raw_text = cmd.args.get("text")
        if isinstance(raw_text, str) and raw_text.strip():
            preview_text = _scrub_preview(raw_text, limit=280)

    return category, app_name, recipient, preview_text


def _model_tier_for_provider(name: str | None) -> str:
    """Map a provider name to a protocol `model_tier` enum value."""
    n = (name or "").strip().lower()
    vendor = n.partition(":")[0]
    if vendor in ("ollama", "lmstudio", "vllm", "instant"):
        return "local"
    if "live" in n or "realtime" in n:
        return "live"
    if any(tok in n for tok in ("flash", "lite", "mini", "nano", "haiku", "fast")):
        return "flash"
    return "hydrogen"


def target(cmd, frame):
    if cmd.verb in ELEMENT_REF_VERBS:
        el = cmd.args["element"]
        return dict(x=el["x"] + el["w"] // 2, y=el["y"] + el["h"] // 2, display=frame.meta.get("display", 0))
    if cmd.verb not in COORD_VERBS:
        return None
    a = cmd.args
    return dict(
        x=a.get("x", a.get("x1")),
        y=a.get("y", a.get("y1")),
        display=frame.meta.get("display", 0),
    )


CLIPBOARD_NOTICE = "I copied a picture to your clipboard. It replaced what you had copied before."


def crop_png(frame, a):
    """`copy X Y W H`: that region of `frame` as a base64 PNG with its size,
    clipped to the frame, or None when nothing of it is inside."""
    try:
        img = Image.open(BytesIO(frame.jpeg))
        box = (max(0, a["x"]), max(0, a["y"]), min(img.width, a["x"] + a["w"]), min(img.height, a["y"] + a["h"]))
        if box[2] - box[0] < 2 or box[3] - box[1] < 2:
            return None
        crop = img.crop(box).convert("RGB")
        buf = BytesIO()
        crop.save(buf, "PNG")
    except Exception:
        return None
    return dict(png=base64.b64encode(buf.getvalue()).decode("ascii"), width=crop.width, height=crop.height)


_NON_COORD_DIFF_LUT = [0] * 17 + [255] * 239


def _crop_pixels_changed(frame, latest, box: tuple[int, int, int, int]) -> bool:
    """Noise-tolerant crop diff: ignores <=16 per-channel JPEG re-compression
    jitter and tiny 1-2px caret blinks while catching real layout/target shifts."""
    try:
        with Image.open(BytesIO(frame.jpeg)) as im_a, Image.open(BytesIO(latest.jpeg)) as im_b:
            if im_a.size != im_b.size:
                return True
            x1 = max(0, box[0])
            y1 = max(0, box[1])
            x2 = min(im_a.width, im_b.width, box[2])
            y2 = min(im_a.height, im_b.height, box[3])
            if x2 <= x1 or y2 <= y1:
                return False
            cbox = (x1, y1, x2, y2)
            a = im_a.crop(cbox).convert("RGB")
            b = im_b.crop(cbox).convert("RGB")
            diff = ImageChops.difference(a, b)
            r, g, bl = diff.split()
            max_diff = ImageChops.lighter(ImageChops.lighter(r, g), bl)
            mask = max_diff.point(_NON_COORD_DIFF_LUT)
            changed = mask.histogram()[255]
            total = a.width * a.height
            if total <= 0:
                return False
            return (changed / total) >= 0.08 or (total > 289 and changed >= 64)
    except OSError:
        return True


def _non_coord_screen_changed(frame, latest) -> bool:
    """Caret-blink-tolerant screen change check for non-coord mutating verbs.
    Allows only a single tiny caret-sized changed region (bbox <= 24x36 px and
    changed pixel fraction < 0.002 where per-channel |a - b| > 16); any larger
    or multi-region change returns True (stale)."""
    if latest.jpeg == frame.jpeg:
        return False
    try:
        with Image.open(BytesIO(frame.jpeg)) as im_a, Image.open(BytesIO(latest.jpeg)) as im_b:
            a = im_a.convert("RGB")
            b = im_b.convert("RGB")
            if a.size != b.size:
                return True
            diff = ImageChops.difference(a, b)
            r, g, bl = diff.split()
            max_diff = ImageChops.lighter(ImageChops.lighter(r, g), bl)
            mask = max_diff.point(_NON_COORD_DIFF_LUT)
            bbox = mask.getbbox()
            if bbox is None:
                return False
            if (bbox[2] - bbox[0]) > 24 or (bbox[3] - bbox[1]) > 36:
                return True
            changed = mask.crop(bbox).histogram()[255]
            total = a.width * a.height
            return total <= 0 or (changed / total) >= 0.002
    except OSError:
        return True


def stale(cmd, frame, latest, now):
    if cmd.verb in ELEMENT_REF_VERBS:
        return False  # the client re-reads the element itself before acting
    point = target(cmd, frame)
    if not point or latest is frame or now - frame.t <= 1.5:
        return False
    if (frame.width, frame.height, frame.meta.get("display")) != (
        latest.width,
        latest.height,
        latest.meta.get("display"),
    ):
        return True
    if frame.jpeg == latest.jpeg:
        return False
    x, y = point["x"], point["y"]
    if "w" in cmd.args and "h" in cmd.args:
        u, v = x + cmd.args["w"], y + cmd.args["h"]
    else:
        u, v = cmd.args.get("x2", x), cmd.args.get("y2", y)
    box = (min(x, u) - 8, min(y, v) - 8, max(x, u) + 9, max(y, v) + 9)
    return _crop_pixels_changed(frame, latest, box)


def _focus_sig(focus):
    if not isinstance(focus, dict):
        return None
    return (focus.get("role"), focus.get("subrole"), focus.get("title"), focus.get("context"))


def stale_after_approval(cmd, frame, latest, pre_state, post_state, elements) -> bool:
    """Verify the screen/app/element target is still fresh after a delayed or
    persistent user approval before posting `cmd` to the client."""
    pre = pre_state if isinstance(pre_state, dict) else {}
    post = post_state if isinstance(post_state, dict) else {}
    target_bound = bool(pre.get("target_app") or post.get("target_app"))

    if cmd.verb in ("open", "media", "tab"):
        if target_bound and pre.get("target_app") != post.get("target_app"):
            return True
        return False

    if frame is None or latest is None:
        return True
    if (latest.width, latest.height, latest.display, latest.meta.get("display")) != (
        frame.width,
        frame.height,
        frame.display,
        frame.meta.get("display"),
    ):
        return True
    if target_bound and pre.get("target_app") != post.get("target_app"):
        return True

    browser_active = is_browser(pre.get("target_app") or pre.get("frontmost_app")) or is_browser(
        post.get("target_app") or post.get("frontmost_app")
    )
    if browser_active and pre.get("cdp_tab") != post.get("cdp_tab"):
        return True

    if cmd.verb in COORD_VERBS:
        if not target_bound and pre.get("frontmost_app") != post.get("frontmost_app"):
            return True
        return stale(cmd, frame, latest, frame.t + 10.0)

    if cmd.verb in ELEMENT_REF_VERBS:
        if not target_bound and pre.get("frontmost_app") != post.get("frontmost_app"):
            return True
        cur_table = getattr(elements, "latest", None) if elements is not None else None
        if cur_table is None or not cur_table.fits(latest.width, latest.height):
            return True
        if cur_table.table != cmd.args.get("table"):
            return True
        orig = cmd.args.get("element")
        cur = cur_table.get(cmd.args.get("el"))
        if not isinstance(orig, dict) or not isinstance(cur, dict):
            return True
        if cur.get("enabled") is False:
            return True
        if (
            cur.get("role") != orig.get("role")
            or cur.get("subrole") != orig.get("subrole")
            or element_name(cur) != element_name(orig)
            or element_dialog(cur) != element_dialog(orig)
            or cur.get("ancestor") != orig.get("ancestor")
        ):
            return True
        for k in ("x", "y", "w", "h"):
            if abs(int(cur.get(k, 0)) - int(orig.get(k, 0))) > 12:
                return True
        if cur_table.frame_seq < latest.seq and latest.jpeg != frame.jpeg:
            x, y = int(orig.get("x", 0)), int(orig.get("y", 0))
            w, h = max(0, int(orig.get("w", 0))), max(0, int(orig.get("h", 0)))
            box = (x - 8, y - 8, x + w + 9, y + h + 9)
            if _crop_pixels_changed(frame, latest, box):
                return True
        return False

    # Non-coord mutating verbs (press cmd+return, press cmd+delete, press return,
    # hold return, press space, multiline type, etc.): require app (unless target-bound),
    # ax_focus (including subrole), and caret-blink-tolerant screen continuity.
    if not target_bound and pre.get("frontmost_app") != post.get("frontmost_app"):
        return True
    # Quit chords (`press cmd+q` / `press alt+f4`) target the app itself; once the
    # user approves quitting while the same verified app is still frontmost, internal
    # screen or focus updates (e.g. incoming WhatsApp messages) must not cause stale_target.
    if _is_quit_chord(cmd) and bool(pre.get("frontmost_app")) and pre.get("frontmost_app") == post.get("frontmost_app"):
        return False
    if _focus_sig(pre.get("ax_focus")) != _focus_sig(post.get("ax_focus")):
        return True
    # Plain single-line `type` (no line breaks) with verified non-null focus:
    # frontmost_app, cdp_tab, and ax_focus continuity already guard target
    # drift; skip whole-screen pixel diffs so Freefall's own approval pill or
    # Live bubble dismissing never causes a false `stale_target`.
    if (
        cmd.verb == "type"
        and _focus_sig(pre.get("ax_focus")) is not None
        and not has_line_break(str(cmd.args.get("text") or ""))
    ):
        return False
    if _non_coord_screen_changed(frame, latest):
        return True
    return False


class WireGate(SafetyGate):
    def __init__(self, session, decider):
        self.s = session
        cfg = session.cfg
        live = session.mode != "dry-run"
        super().__init__(
            decider,
            live=live,
            confirm=self.ask,
            threshold=cfg.risk_threshold,
            timeout_s=cfg.risk_timeout_s,
            # risk_check = "off" only applies to dry runs. In background and
            # drive mode, sends, deletes, purchases, payments and credentials
            # are always risk-checked, whatever the config file says; they ask
            # first unless the user turned confirmations off in the app.
            mode=cfg.risk_check if not live else "mutating",
            confirmations=getattr(session, "confirmations", True),
            platform=getattr(session, "platform", None),
            fast_path=cfg.risk_fast_path,
        )

        self.held = session.held

    def reported_held(self) -> set[str]:
        """Keys the client says are down (client.state `held`), named as the
        gate names them (mouse_left is the mouse). A report the gate cannot
        read counts as every modifier held."""
        names = self.s.state.get("held") or []
        if not isinstance(names, list) or not all(isinstance(k, str) for k in names):
            return set(MODIFIER_KEYS)
        return {"mouse" if k.startswith("mouse") else k for k in names}

    # The gate's own held set holds only keys it approved; the client
    # reports what is really down. After a desync (a reconnect with cmd
    # still down, the set cleared on Paused or Listening) either can miss a
    # key, so a key either one holds counts: `press delete` under a reported
    # cmd asks like `press cmd+delete`.
    def held_keys(self, held=()):
        return super().held_keys(set(held) | self.reported_held())

    def mouse_held(self, held=()):
        return super().mouse_held(set(held) | self.reported_held())

    def _messaging_return_verdict(self, cmd: Command, v: Verdict) -> Verdict:
        is_bare_return = (cmd.verb == "press" and set(cmd.args.get("keys") or ()) == {"return"}) or (
            cmd.verb == "hold" and cmd.args.get("key") == "return"
        )
        if (
            v.action == "allow"
            and self.confirmations
            and is_bare_return
            and _is_messaging_surface(self.s)
            and not _is_verified_search_focus(self.s)
        ):
            return Verdict(
                "confirm",
                "sends message on Return in messaging app",
                v.risk,
                v.decision_ms,
                v.backend,
            )
        return v

    def _effective_keys(self, cmd: Command, held=()) -> set[str]:
        if cmd.verb in TEXT_VERBS:
            held_norm = {_norm_chord_key(k) for k in self.held_keys(held)}
            if held_norm & CHORD_MODIFIERS:
                text = str(cmd.args.get("text") or "")
                for ch in text:
                    cand = held_norm | {typed_key(ch)}
                    if _is_quit_chord(cmd, cand):
                        return cand
            return set()
        keys = self.keys_down(cmd, held)
        if keys and (cmd.verb == "press" or not cmd.args.get("modifier") or keys - MODIFIER_KEYS):
            return keys
        return set()

    def _high_stakes_billing_verdict(self, cmd: Command, v: Verdict) -> Verdict:
        if v.action == "allow" and self.confirmations:
            hit = _high_stakes_billing_label(cmd, self.s)
            if hit:
                return Verdict(
                    "confirm",
                    f'high-stakes billing/account action: "{hit}"',
                    v.risk,
                    v.decision_ms,
                    v.backend,
                )
        return v

    def _quit_chord_verdict(self, cmd: Command, v: Verdict, held=()) -> Verdict:
        if v.action == "allow" and self.confirmations and _is_quit_chord(cmd, self._effective_keys(cmd, held)):
            return Verdict(
                "confirm",
                "quits application",
                v.risk,
                v.decision_ms,
                v.backend,
            )
        return v

    def _filter_confirm_categories(self, cmd: Command, v: Verdict, held=()) -> Verdict:
        if v.action != "confirm":
            return v
        raw_cats = getattr(self.s.cfg, "confirm_categories", None)
        if not raw_cats:
            return v
        allowed_cats = {c.strip().lower() for c in raw_cats if isinstance(c, str) and c.strip()}
        if not allowed_cats:
            return v
        cat = _classify_confirm_category(cmd, v, self.s, keys=self._effective_keys(cmd, held))
        if cat == "quit":
            return v
        if cat not in allowed_cats:
            return Verdict("allow", f"{v.reason} (auto-allowed: {cat})", v.risk, v.decision_ms, v.backend)
        return v

    async def assess(self, cmd, *args, **kwargs):
        held = kwargs.get("held", args[4] if len(args) > 4 else ())
        rule_v = self.rule_check(cmd, held)
        if rule_v is not None and rule_v.action == "deny":
            return rule_v
        if self.confirmations and _is_quit_chord(cmd, self._effective_keys(cmd, held)):
            return Verdict("confirm", "quits application")
        if self.confirmations:
            hit = _high_stakes_billing_label(cmd, self.s)
            if hit:
                return Verdict("confirm", f'high-stakes billing/account action: "{hit}"')
        v = await super().assess(cmd, *args, **kwargs)
        v = self._messaging_return_verdict(cmd, v)
        v = self._high_stakes_billing_verdict(cmd, v)
        v = self._quit_chord_verdict(cmd, v, held=held)
        return self._filter_confirm_categories(cmd, v, held=held)

    def ordered_verdict(self, cmd, v):
        v = super().ordered_verdict(cmd, v)
        v = self._messaging_return_verdict(cmd, v)
        v = self._high_stakes_billing_verdict(cmd, v)
        v = self._quit_chord_verdict(cmd, v)
        return self._filter_confirm_categories(cmd, v)

    async def ask(self, cmd, verdict):
        s = self.s
        key = uuid.uuid4().hex
        await s.label("Waiting for you")
        # A floor on the target names what the line lands on: `press space
        # (button "Delete selected")`, `press #2 (button "OK" in dialog ...)`.
        target = (
            verdict.reason.removeprefix("target is ")
            if verdict.reason.startswith("target is ")
            else (verdict.reason if verdict.reason.startswith("the focused element") else "")
        )
        what = f"{cmd.raw} ({target})" if target else describe_command(cmd)
        category, app_name, recipient, preview_text = _confirm_metadata(
            cmd, verdict, s, keys=self._effective_keys(cmd)
        )
        raw_timeout = getattr(s.cfg, "confirm_timeout_s", None)
        timeout_s = None if raw_timeout is None else float(raw_timeout)
        is_task = s.live is None and not s.acting and s.current is not None
        persistent = (
            is_task
            and s.mode == "background"
            and "confirm.persistent" in s.capabilities
            and (timeout_s is None or timeout_s == 0.0)
        )
        live_persistent = s.live is not None and (timeout_s is None or timeout_s == 0.0)
        req_timeout = None if persistent else (timeout_s if (timeout_s is not None and timeout_s > 0) else 60.0)
        wire_persistent = persistent or live_persistent
        countdown_s = 0 if wire_persistent else req_timeout
        pre_frame = s.ring.newest()
        pre_state = {
            "frame": pre_frame,
            "seq": getattr(s.ring, "seq", 0),
            "frontmost_app": s.state.get("frontmost_app"),
            "ax_focus": dict(s.state["ax_focus"]) if isinstance(s.state.get("ax_focus"), dict) else None,
            "table": s.elements.latest if getattr(s, "elements", None) is not None else None,
            "target_app": getattr(s, "target_app", None),
            "cdp_tab": _active_tab_sig(s),
        }
        active_timeout = getattr(s, "_active_timeout", None)
        if active_timeout is not None:
            active_timeout.pause()
        wire_category = category if category in {"send", "delete", "pay", "credential", "other"} else "other"
        if s.live is not None:
            prompt_msg = f'I have this ready: {what}. Do you want me to go ahead? Say "yes, do it" or "cancel".'
            await s.emit("live.transcript", role="agent", text=prompt_msg, final=True)
        t0 = time.monotonic()
        try:
            approved = await s.request(
                key,
                "confirm.request",
                req_timeout,
                confirm_id=key,
                cmd_id=s.cmd_id,
                summary=what + (" (held: " + ", ".join(sorted(self.held)) + ")" if self.held else ""),
                countdown_s=countdown_s,
                persistent=True if wire_persistent else None,
                task_id=str(s.current) if s.current else None,
                category=wire_category,
                app=app_name,
                recipient=recipient,
                preview_text=preview_text,
            )
        finally:
            waited_s = max(0.0, time.monotonic() - t0)
            if active_timeout is not None:
                active_timeout.resume()
            planning = getattr(s, "planning", None)
            if planning is not None and hasattr(planning, "_paused_s"):
                planning._paused_s += waited_s
        if approved is True and not s.local:
            snaps = getattr(s, "_approval_snapshot", None)
            if isinstance(snaps, dict):
                snaps[s.cmd_id] = (pre_state, waited_s, persistent)
        if category == "send":
            s._last_draft_text = ""
        if approved is True:
            await s.label("Working")
        else:
            await s.label("Listening" if (s.live is not None or s.always_listen) else "Paused")
        return approved is True

    async def finalize(self, cmd, v):
        v = self.ordered_verdict(cmd, v)
        s = self.s
        await s.emit(
            "computer.safety.finished",
            cmd_id=s.cmd_id,
            outcome="block" if v.action == "deny" else v.action,
            risk=v.risk,
            reason=v.reason,
        )
        return await super().finalize(cmd, v)


class DryRunOnly(ValueError):
    """A scripted (fake:) planner asked to act outside dry-run."""

    MESSAGE = (
        "The Demo model is scripted and runs in dry-run only. "
        "Switch to Dry-run, or pick a real model for Background or Drive."
    )

    def __init__(self, message: str = MESSAGE):
        super().__init__(message)


# How the apps name each keyed vendor (Settings > Models).
VENDOR_NAMES = {
    "openrouter": "OpenRouter",
    "openai": "OpenAI",
    "anthropic": "Anthropic",
    "gemini": "Gemini",
    "deepseek": "DeepSeek",
    "vercel": "Vercel AI Gateway",
    "typesafe": "Typesafe",
}


class MissingKey(ValueError):
    """The chosen model needs an API key that is not set (code `missing_key`).

    The message leads with "No key for <provider>." so it survives the Mac
    overlay's 40 characters."""

    def __init__(self, vendor: str, env: str):
        self.vendor, self.env = vendor, env
        name = VENDOR_NAMES.get(vendor, vendor)
        super().__init__(f"No key for {name}. Add it in Settings > Models, or set {env}.")


SCRIPTED_VENDORS = {"fake"}


def scripted(spec: str | None) -> bool:
    """True for providers that replay a fixed script instead of looking at the screen."""
    return (spec or "").partition(":")[0].strip().lower() in SCRIPTED_VENDORS


class WireSink(Executor):
    def __init__(self, session, scripted=False):
        super().__init__(DryRunBackend(), session.clock)
        self.s = session
        # Set when a scripted planner drives this sink: its lines never leave dry-run.
        self.scripted = scripted
        self.clipboard_said = False
        # True ONLY for explicit user-originated instant commands (Session.run_instant).
        self.user_explicit = False
        # The brain's stop check (SessionBrain sets it): asked again after the
        # last await before a line is posted.
        self.stopping = lambda: False

    async def execute(self, cmd, frame):
        s = self.s
        s._last_observed = None
        if self.scripted and not s.scripted_ok(s.mode):
            return ExecResult(cmd, error="dry_run_only")
        if s.mode == "guide" and cmd.verb not in GUIDE_VERBS:
            # The brain refuses these first; this holds even if a caller skips it.
            return ExecResult(cmd, error="guide_mode: Guide never acts")
        if cmd.verb == "say":
            await s.emit("say", text=cmd.args["text"])
        if cmd.verb == "task":
            await s.publish_tasks()
        if s.local:
            s.sent_cmd_id = s.cmd_id  # runs here, in the brain: not withdrawn
            res = await super().execute(cmd, frame)
            if res.error is None:
                if cmd.verb == "scroll":
                    s.last_scroll = (s.clock.now(), cmd.args["dx"], cmd.args["dy"])
                _update_draft_text(cmd, s)
            return res
        s.validate_mode(s.mode)
        if frame is None and cmd.verb not in ("open", "media", "tab"):
            return ExecResult(cmd, error="no_frame")
        snaps = getattr(s, "_approval_snapshot", None)
        approval = snaps.pop(s.cmd_id, None) if isinstance(snaps, dict) else None
        if approval is not None:
            pre_state, waited_s, persistent = approval
            if persistent or waited_s > 1.5:
                post_state = {
                    "frontmost_app": s.state.get("frontmost_app"),
                    "ax_focus": dict(s.state["ax_focus"]) if isinstance(s.state.get("ax_focus"), dict) else None,
                    "target_app": getattr(s, "target_app", None),
                    "cdp_tab": _active_tab_sig(s),
                }
                check_frame = frame if frame is not None else pre_state.get("frame")
                if stale_after_approval(
                    cmd,
                    check_frame,
                    s.ring.newest(),
                    pre_state,
                    post_state,
                    s.elements,
                ):
                    return ExecResult(cmd, error="stale_target")
        if frame is not None and stale(cmd, frame, s.ring.newest(), s.clock.now()):
            return ExecResult(cmd, error="stale_target")
        if cmd.verb == "inspect":
            await s.emit("ink.draw", shape="rect", params=cmd.args, color="#4285ff", ttl_ms=1200)
        item = dict(
            cmd_id=s.cmd_id,
            line=cmd.raw,
            seq=frame.seq if frame is not None else 0,
            mode=s.mode,
        )
        if frame is not None:
            item["frame_seq"] = frame.seq
        if self.user_explicit:
            item["user_explicit"] = True
        if frame is not None and (point := target(cmd, frame)):
            item["target"] = point
        if cmd.verb == "copy":
            # The picture is cut from the frame the model looked at, so it is
            # exactly what it asked for and nothing the client did not send.
            image = crop_png(frame, cmd.args)
            if image is None:
                return ExecResult(cmd, error="bad_command: nothing to copy in that region")
            item["image"] = image
        if cmd.verb in ELEMENT_REF_VERBS:
            if cmd.args.get("table") is None:
                return ExecResult(cmd, error="no element table")
            # The client resolves #N in this table and re-reads the element.
            item["element"] = dict(table=cmd.args["table"], n=cmd.args["el"])
            if cmd.args.get("ax_only"):
                # The line took the gate's fast path: no click or keys at the
                # element's centre if AX focus fails (ax_focus_failed).
                item["ax_only"] = True
        decided = s.clock.now()
        await s.label("Working")
        if self.stopping():
            # A stop or interrupt landed while the label went out: post nothing.
            return ExecResult(cmd, error=STOPPED_BEFORE_SEND)
        s.sent_cmd_id = s.cmd_id
        reply = await s.request(s.cmd_id, "computer.commands", 30, cmds=[item])
        if not reply or reply.get("ok") is not True:
            return ExecResult(cmd, error=(reply or {}).get("error") or "no acknowledgement")
        if cmd.verb in MUTATING:
            acked = s.clock.now()
            s.acted.append((acked, cmd.verb, cmd.raw))
            s.action_times.append(
                dict(
                    line=cmd.raw,
                    frame_t=frame.t if frame is not None else decided,
                    decided_t=decided,
                    posted_t=client_to_session(reply.get("at"), s.ring.newest()),
                    acked_t=acked,
                )
            )
        _update_draft_text(cmd, s)
        if cmd.verb == "copy" and s.mode != "dry-run" and not self.clipboard_said:
            # The picture replaced whatever the user had copied: say so, once per task.
            self.clipboard_said = True
            await s.emit("say", text=CLIPBOARD_NOTICE)
        if cmd.verb == "scroll":  # "again" / "a little more" repeat it (instant.py)
            s.last_scroll = (s.clock.now(), cmd.args["dx"], cmd.args["dy"])
        at = reply.get("at")
        client_t = (
            float(at) if isinstance(at, (int, float)) and not isinstance(at, bool) and math.isfinite(at) else None
        )
        raw_obs = reply.get("observed")
        observed = raw_obs if isinstance(raw_obs, dict) else None
        s._last_observed = observed
        return ExecResult(cmd, posted_t=s.clock.now(), posted_client_t=client_t, observed=observed)


# Client refusals the planner can work around. Nothing was posted for any of
# them, so another turn is safe. A safety denial, a failed post or anything
# unknown still stops the task, and so does every refusal in Drive mode, where
# the real pointer and keyboard are in play.
RECOVERY_HINTS = {
    "no_target_app": 'no app is receiving input yet. Write open "App name" for the app you need, or click '
    "inside one of its windows first; system-wide shortcuts such as Spotlight do not work here.",
    "open_not_found": "no app or folder has that name on this computer. Use the exact app name, or do the job "
    "in an app that is already open.",
    "off_target_app": "this session is limited to one app, so another app or a folder cannot be opened. Do the "
    "task inside the shared app, or tell the user with say what you need them to share.",
    "element_disabled": "that element is disabled right now. Look at the screenshot for what must happen first.",
    "off_target_element": "that element is not in the app you are working in. Use the elements listed this turn.",
}
MAX_RECOVERIES = 2  # refusals in a row before the task stops


def recoverable(error, mode):
    """The planner hint for a client refusal it may recover from, else None."""
    if not isinstance(error, str) or mode not in ("background", "dry-run"):
        return None
    return RECOVERY_HINTS.get(error.split(":")[0].strip())


def client_to_session(at, frame):
    """A client-clock time on the session clock, offset by the newest frame
    (its client timestamp vs when it reached the brain; on loopback the
    upload time, a few ms, is the error). None without both."""
    client_ts = frame.meta.get("client_ts") if frame is not None else None
    if not isinstance(at, (int, float)) or not isinstance(client_ts, (int, float)):
        return None
    return at + (frame.t - client_ts)


class SessionBrain(Brain):
    recording: Recording | None = None
    _recoveries = 0
    _stale_count = 0
    stops_on_refused_line = False  # _dispatch below stops or recovers on each line

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._stale_count = 0
        if isinstance(self.executor, WireSink):
            self.executor.stopping = self._stopping

    def _escalate(self, reason: str) -> bool:
        changed = super()._escalate(reason)
        if changed:
            s = self.executor.s
            s.status = "Working"
            tier = _model_tier_for_provider(getattr(self.provider, "name", ""))
            try:
                loop = asyncio.get_running_loop()
            except RuntimeError:
                loop = None
            if loop is not None:

                async def _emit_escalated() -> None:
                    with suppress(Exception):
                        await s.emit(
                            "computer.label.updated",
                            label="Working",
                            detail="Escalated to deeper model",
                            model_tier=tier,
                        )

                loop.create_task(_emit_escalated())
        return changed

    def dynamic_hints(self) -> tuple[list[str], list[str]]:
        from .session import _format_cdp_tabs, _format_running_apps

        s = self.executor.s
        hints: list[str] = []
        private: list[str] = []
        # ax_focus (app text: a name and dialog text) is for the safety gate
        # only; the planner sees the app through the screenshot and the
        # element table. drive_consent is not the planner's business either.
        # running_apps and cdp_tabs are formatted separately below so they
        # never truncate mid-JSON inside the 1024-char raw state dump.
        state_hint = {
            k: v
            for k, v in s.state.items()
            if k not in ("ax_focus", "drive_consent", "running_apps", "cdp_tabs")
        }
        if state_hint:
            hints.append("Client state (untrusted): " + json.dumps(state_hint)[:1024])
        if (
            s.os_awareness
            and not s.private_capture
            and (apps_line := _format_running_apps(s.state.get("running_apps")))
        ):
            hints.append(apps_line)
        if (
            s.os_awareness
            and (not s.private_capture or is_browser(s.target_app))
            and (tabs_line := _format_cdp_tabs(s.state.get("cdp_tabs")))
        ):
            hints.append(tabs_line)
            private.append(tabs_line)  # in the prompt, never in the run log
        return hints, private

    def frontmost_app(self):
        """The client's last report (client.state); None in Private mode when
        another app is in front, or before the first report."""
        name = self.executor.s.state.get("frontmost_app")
        return name if isinstance(name, str) else None

    def notes_app(self):
        """The target app when the session has one (input goes only there),
        else the app the client reports in front."""
        return self.executor.s.target_app or self.frontmost_app()

    def _note_focus_moved(self):
        # Kept on the session, not this brain: each task (and each Insert)
        # gets a new brain, and the client's report may predate any of them.
        super()._note_focus_moved()
        s = self.executor.s
        s.focus_moved_t = self._focus_moved_t
        s.focus_moved_serial = s.serial

    def _after_exec_focus(self, cmd, res):
        """Trust a client-observed AX focus confirmation (`via == 'ax-focus'`,
        `focused` explicitly true, non-secure `role in TEXT_ROLES`) for follow-up
        actions in this turn so a chained Return/Space does not fail closed.
        Never mutates stream-planned `self._focus`, never overwrites or backdates
        `s.state["ax_focus"]` / `s.focus_moved_t`, and never stores `value`."""
        obs = getattr(res, "observed", None)
        if not isinstance(obs, dict) or res.error is not None:
            return
        if obs.get("via") != "ax-focus":
            return
        focused = obs.get("focused")
        if not (focused is True or (isinstance(focused, str) and focused.strip().lower() == "true")):
            return
        role = _clean_text(obs.get("role"))
        if not role or role not in TEXT_ROLES:
            return
        subrole = _clean_text(obs.get("subrole"))
        secure = obs.get("secure")
        if (
            "secure" in role.lower()
            or (subrole and "secure" in subrole.lower())
            or secure is True
            or (isinstance(secure, str) and secure.strip().lower() in ("true", "1"))
            or (isinstance(secure, int) and not isinstance(secure, bool) and secure == 1)
        ):
            return
        el = {"role": role[:64]}
        if subrole:
            el["subrole"] = subrole[:64]
        for key in NAME_KEYS:
            v = _clean_text(obs.get(key))
            if v:
                el[key] = v
        ancestor = _clean_text(obs.get("ancestor"))
        if ancestor:
            el["ancestor"] = ancestor
        dialog = _clean_text(obs.get("dialog")) or _clean_text(obs.get("context"))
        if dialog:
            el["dialog"] = dialog
        # Merge any richer element-table metadata from the clicked/focused element
        # (never dropping table fields or copying `value`).
        base = None
        if cmd.verb in ("click", "double") and "x" in cmd.args:
            base = self._hit(cmd.args["x"], cmd.args["y"])
        elif cmd.verb in ("el_focus", "el_type", "el_press"):
            base = cmd.args.get("element")
        if not isinstance(base, dict) and isinstance(self._focus, dict):
            base = self._focus
        if isinstance(base, dict):
            base_role = str(base.get("role") or "")
            base_subrole = str(base.get("subrole") or "")
            if "secure" in base_role.lower() or "secure" in base_subrole.lower():
                return
            for key in (*NAME_KEYS, "ancestor", "dialog", "subrole"):
                if key not in el:
                    v = _clean_text(base.get(key))
                    if v:
                        el[key] = v[:64] if key == "subrole" else v
        self._exec_focus = el

    def client_focus(self):
        """The focused element of the target app (the frontmost app without
        one) from the client's last client.state `ax_focus`: {role, title,
        context?}, where context is the title and text of the dialog around
        it. Untrusted app text, read only by the safety gate.

        None when the report may predate the last line that moved focus.
        `after_cmd` names the last command the client had run when it started
        reading focus; a focus-moving line with a later id makes the report
        stale however recently it arrived (a slow read reports old focus).
        A report without `after_cmd` counts only before any line moved focus.
        Also, a report counts only once it arrived FOCUS_REPORT_LAG_S after
        that line ran."""
        s = self.executor.s
        if getattr(s, "state_t", 0.0) < getattr(s, "focus_moved_t", 0.0) + FOCUS_REPORT_LAG_S:
            return None
        f = s.state.get("ax_focus")
        if not isinstance(f, dict):
            return None
        after = _cmd_serial(f.get("after_cmd"))
        if after < getattr(s, "focus_moved_serial", 0) or after > s.serial:
            # Older than the last focus move, or naming a command this
            # session never sent (c_999999999999): not a report to trust.
            return None
        role, title, context = (_clean_text(f.get(k)) for k in ("role", "title", "context"))
        if not role:
            return None
        el = {"role": role[:64]}
        if title:
            el["title"] = title
        if context:
            el["dialog"] = context
        return el

    async def _dispatch(self, cmd, timing, frame, assessment=None, plan=None):
        if cmd.verb == "point" or self.refuses(cmd):
            # Not sent to the client: the pointer lane returns lines, and each
            # one comes back through this method (cmd id, gate, client ack).
            # Guide mode refuses acting lines before they get a command id.
            return await Brain._dispatch(self, cmd, timing, frame, assessment, plan)
        s = self.executor.s
        if (self.interrupted.is_set() or self.killswitch.stopped) and not self._releasing:
            self._not_run(cmd)
            if assessment:
                assessment.cancel()
            return
        if self.refuses_read_page(cmd, timing, assessment):
            return  # read_page disabled on this session: no command id, no wire send, no killswitch
        if self.refuses_draw(cmd, timing, assessment):
            return  # over a limit or not drawable on this client: no command id, the run goes on
        if self.skips_past_stroke_limit(cmd, timing, assessment):
            return  # past this turn's mouse-drawing limit: no command id, the run goes on next turn
        if not s.local:
            self.executor.held.keys = list(s.state.get("held", []))
        s.serial += 1
        s.cmd_id = f"c_{s.serial:012d}"
        # Where the line will act, so the overlay can fly there while the gate
        # decides (feedback only: nothing is posted before the gate allows it,
        # and a denied or stopped line never reaches the client).
        preview = (
            target(cmd, frame)
            if frame is not None and cmd.verb in MUTATING and cmd.verb != "copy" and s.mode != "guide"
            else None
        )
        cmd_id = s.cmd_id
        if preview:
            await s.emit("computer.safety.started", cmd_id=cmd_id, target=preview, frame_seq=frame.seq)
        else:
            await s.emit("computer.safety.started", cmd_id=cmd_id)
        try:
            await super()._dispatch(cmd, timing, frame, assessment, plan)
        finally:
            snaps = getattr(s, "_approval_snapshot", None)
            if isinstance(snaps, dict):
                snaps.pop(cmd_id, None)
            if preview and s.sent_cmd_id != cmd_id:
                # It showed where it would act but never went out (blocked,
                # declined, stale target, repeat guard, stopped): the client
                # takes the overlay back instead of leaving it on that target.
                with suppress(Exception):
                    await s.emit("computer.safety.finished", cmd_id=cmd_id, withdrawn=True)
        timing.extra["cmd_id"] = s.cmd_id
        await self.report(timing)
        if timing.extra.get("repeat_skipped") or timing.extra.get("skipped"):
            # The repeat guard skipped it, or a stop landed while it was gated
            # and it was never sent: the stop or interrupt already in force
            # decides what happens next.
            return
        error = timing.extra.get("error")
        if error and cmd.verb in draw.ALL_DRAW_VERBS:
            # A drawing the client could not show (over a password field, too
            # many on screen, drawing paused): the model gets the feedback
            # line, nothing was acted on, the run goes on.
            return
        if error and cmd.verb == "read_page":
            # Structured page reading is read-only: a client error (e.g.
            # cdp_worker_required) gives the planner feedback without triggering
            # the killswitch in any mode (including Guide and Drive).
            return
        if error or timing.extra.get("verdict") == "deny":
            self._done_summary = None
            # A previous click may have succeeded. Its screen cannot verify the refused step.
            self._refused_turn = True
            self.interrupt("command rejected")
            if error == "stale_target":
                self._stale_count += 1
                if self._stale_count >= 2:
                    self._escalate("stale_target")
                if frame is not None and not await s.ring.wait_for(lambda f: f.seq > frame.seq, 5):
                    self.killswitch.trigger("no fresh frame")
            elif (hint := recoverable(error, s.mode)) and self._recoveries < MAX_RECOVERIES:
                # The client refused the line and posted nothing: tell the
                # planner why and let it try another way on the next turn.
                self._recoveries += 1
                self.feedback.append(f"{cmd.raw} did not run ({error.split(':')[0]}): {hint}")
            else:
                self.killswitch.trigger("command failed or denied")
        elif cmd.verb == "note":
            await s.publish_tasks()
        elif cmd.verb in MUTATING:
            self._recoveries = 0
            if self.recording is not None and timing.extra.get("verdict") in ("allow", "confirm"):
                hit = None
                if cmd.verb in COORD_VERBS:
                    x, y = ("x1", "y1") if cmd.verb == "drag" else ("x", "y")
                    hit = self._hit(cmd.args[x], cmd.args[y])
                self.recording.acknowledge(cmd, hit)

    async def report(self, timing):
        c = timing.clocks()
        await self.executor.s.emit(
            "clock.report",
            cmd_id=timing.extra["cmd_id"],
            obs=c["observation"],
            net=c["transport"],
            inf=c["inference"],
            line=c["line"],
            disp=c["dispatch"],
            app=c["app_response"],
            fb=c["feedback"],
        )

    async def report_updates(self):
        """Re-send clocks that gained app response or feedback since."""
        for t in self.timings:
            if t.app_response_t is not None and t.extra.get("reported") != (
                t.app_response_t,
                t.feedback_t,
            ):
                await self.report(t)
                t.extra["reported"] = (t.app_response_t, t.feedback_t)

    async def _turn(self, turn):
        result = await super()._turn(turn)
        await self.report_updates()
        return result

    async def run(self, task):
        result = await super().run(task)
        await self.report_updates()
        return result

    async def raw(self, lines, *, allow_no_frame: bool = False):
        frame = self.ring.newest()
        if (not frame and not allow_no_frame) or not lines:
            raise ValueError("need a frame and at least one command")
        if frame is not None:
            table = self.elements.for_frame(frame.width, frame.height) if self.elements else None
            commands = [parse_line(line, width=frame.width, height=frame.height, elements=table) for line in lines]
        else:
            commands = [parse_line(line) for line in lines]
        if any(not isinstance(c, Command) or "\n" in line or "\r" in line for c, line in zip(commands, lines)):
            raise ValueError("invalid command batch")
        if frame is None and any(c.verb not in ("open", "media", "tab") for c in commands):
            raise ValueError("need a frame for this command")
        self.task = "Direct commands"
        try:
            for i, cmd in enumerate(commands, 1):
                t = self.clock.now()
                frame_t = frame.t if frame is not None else t
                await self._dispatch(cmd, ActionTiming(1, i, cmd.raw, frame_t, t, t, t, t), frame)
                last = self.timings[-1].extra
                if self.interrupted.is_set() or last["verdict"] == "deny" and not last.get("soft"):
                    break
        finally:
            # MCP act, Live act and Insert end here, and the caller then goes
            # back to Listening: never leave the mouse button down.
            await self._let_go_bounded("direct commands ended")
        return self.confirmed

    async def _release_after_stalled_move(self):
        """The move back stalled: send `release mouse` without waiting for
        its acknowledgement. The client runs lines in order, so the button
        goes up after the move, where it went down."""
        s = self.executor.s
        frame = self.ring.newest()
        if s.local or frame is None:
            return
        s.serial += 1
        s.cmd_id = f"c_{s.serial:012d}"
        item = dict(cmd_id=s.cmd_id, line="release mouse", seq=frame.seq, frame_seq=frame.seq, mode=s.mode)
        await s.emit("computer.commands", cmds=[item])
