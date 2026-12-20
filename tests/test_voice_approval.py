"""Pillar 4: Voice approval security, bare-Return messaging guard, draft preview, tier labels."""

from __future__ import annotations

import asyncio
import json
import time
from io import BytesIO

import pytest
from PIL import Image

from freefall.audio.wake import match_approval
from freefall.commands import Command, parse_line
from freefall.config import Config
from freefall.decide.local import LocalDecider
from freefall.live.agent import LiveAgent, _match_live_voice_confirm
from freefall.live.base import LiveEvent
from freefall.live.fake import FakeLiveBackend
from freefall.live.resolve import Resolver
from freefall.providers.fake import FakeProvider
from freefall.safety.gate import SafetyGate, Verdict
from freefall.server.dispatch import (
    FOCUS_REPORT_LAG_S,
    WireGate,
    WireSink,
    _classify_confirm_category,
    _confirm_metadata,
    stale_after_approval,
)
from freefall.server.session import Session
from freefall.types import Frame


class FakeWS:
    def __init__(self):
        self.sent: list[dict] = []

    async def send(self, msg):
        if isinstance(msg, str):
            self.sent.append(json.loads(msg))


def _jpeg(w: int = 128, h: int = 96, color: str = "white") -> bytes:
    buf = BytesIO()
    Image.new("RGB", (w, h), color).save(buf, "JPEG")
    return buf.getvalue()


# ------------------------------------------------------- voice approval rules
@pytest.mark.parametrize(
    "bare",
    ["yes", "ok", "okay", "approve", "send it", "confirm", "go ahead", "sure", "do it"],
)
@pytest.mark.parametrize("in_followup", [False, True])
def test_bare_approval_is_strictly_rejected(bare, in_followup):
    assert match_approval(bare, in_followup=in_followup) is None


@pytest.mark.parametrize(
    "phrase",
    [
        "hey freefall approve",
        "hey freefall send it",
        "hey freefall yes",
        "okay freefall confirm",
        "freefall go ahead",
        "um hey freefall send it please",
    ],
)
def test_wake_prefixed_approval_succeeds(phrase):
    assert match_approval(phrase) == "approve"


@pytest.mark.parametrize(
    "phrase",
    [
        "hey freefall reject",
        "hey freefall cancel",
        "hey freefall no",
        "freefall don't send",
        "ok freefall don't send it",
    ],
)
def test_wake_prefixed_reject_succeeds(phrase):
    assert match_approval(phrase) == "reject"


def test_bare_reject_allowed_only_in_followup():
    # Non-stop bare reject phrases require follow-up window
    assert match_approval("don't send", in_followup=False) is None
    assert match_approval("reject", in_followup=False) is None
    assert match_approval("don't send", in_followup=True) == "reject"
    assert match_approval("reject", in_followup=True) == "reject"
    # Emergency bare stop (and i18n is_stop() words) ALWAYS reject regardless of follow-up
    for word in ("stop", "cancel", "abort", "parar", "arrête", "توقف"):
        assert match_approval(word, in_followup=False) == "reject", word
        assert match_approval(word, in_followup=True) == "reject", word


def test_match_approval_rejects_bare_fuzzy_wake():
    # Bare fuzzy/phonetic wake variants must NOT approve; exact/prefixed wake still works
    for bad in ("freefoll send it", "prefall approve", "free hall yes", "free fall send it"):
        assert match_approval(bad, in_followup=True) is None, bad
    assert match_approval("hey free fall send it") == "approve"
    assert match_approval("freefall send it") == "approve"


def test_session_voice_approval_allows_send_and_blocks_destructive_by_default():
    async def run():
        ws = FakeWS()
        cfg = Config(stt="fake:x", provider="fake:demo", decider="local")
        s = Session(cfg, ws=ws)
        loop = asyncio.get_running_loop()

        # 1. Messaging ("send"): bare "yes" does NOT resolve, wake-prefixed "hey freefall send it" DOES
        opened = time.monotonic()
        fut_send = loop.create_future()
        s._pending_confirm = ("c1", "send", fut_send, opened)
        await s._handle_wake_transcript("yes")
        assert not fut_send.done()
        # Pre-confirmation utterance (started speaking BEFORE confirm.request opened) must NOT auto-approve!
        await s._handle_wake_transcript("hey freefall send it", speech_start_t=opened - 0.5)
        assert not fut_send.done()
        # Post-confirmation utterance DOES approve
        await s._handle_wake_transcript("hey freefall send it", speech_start_t=opened + 0.1)
        assert fut_send.done() and fut_send.result() is True

        # Pre-confirmation utterance CAN still reject (fail-closed)
        fut_rej = loop.create_future()
        s._pending_confirm = ("c_rej", "send", fut_rej, opened)
        await s._handle_wake_transcript("stop", speech_start_t=opened - 0.5)
        assert fut_rej.done() and fut_rej.result() is False

        # 2. Destructive ("delete", "pay", "credential", "other"): blocked from voice by default
        for cat in ("delete", "pay", "credential", "other"):
            fut = loop.create_future()
            s._pending_confirm = (f"c_{cat}", cat, fut, opened)
            await s._handle_wake_transcript("hey freefall approve", speech_start_t=opened + 0.1)
            assert not fut.done(), f"{cat} should not be voice-approved by default"
            # Rejection still works!
            await s._handle_wake_transcript("hey freefall cancel", speech_start_t=opened + 0.2)
            assert fut.done() and fut.result() is False

        # 3. With voice_confirm_destructive=True, destructive can be wake-approved
        cfg.voice_confirm_destructive = True
        fut_del = loop.create_future()
        s._pending_confirm = ("c_del2", "delete", fut_del, opened)
        await s._handle_wake_transcript("hey freefall confirm", speech_start_t=opened + 0.1)
        assert fut_del.done() and fut_del.result() is True
        await s.close()

    asyncio.run(run())


# ------------------------------------------------------- _classify_confirm_category security
def test_classify_confirm_category_hardened_against_misclassification():
    s = Session(Config(provider="fake:demo", decider="local"))
    s.state["frontmost_app"] = "Slack"

    # Underscore-joined destructive + send element IDs MUST NOT classify as "send"
    cmd_del_send = Command(
        "el_press",
        {"el": 1, "element": {"role": "AXButton", "title": "Confirm", "id": "delete_and_send"}},
        "press #1",
    )
    assert _classify_confirm_category(cmd_del_send, Verdict("confirm", "risk 0.9"), s) == "delete"

    cmd_pay_sub = Command(
        "el_press",
        {"el": 2, "element": {"role": "AXButton", "title": "Submit", "id": "pay_submit"}},
        "press #2",
    )
    assert _classify_confirm_category(cmd_pay_sub, Verdict("confirm", "risk 0.9"), s) == "pay"

    # Element dialog text drives destructive classification even when button title is "OK"
    cmd_dialog = Command(
        "el_press",
        {
            "el": 3,
            "element": {
                "role": "AXButton",
                "title": "OK",
                "dialog": "Permanently removing 5 items. This cannot be undone.",
            },
        },
        "press #3",
    )
    assert _classify_confirm_category(cmd_dialog, Verdict("confirm", "risk 0.9"), s) == "delete"

    # English inflections/plurals/hyphens and i18n destructive stems
    cases = [
        ("Enter passwords to continue", "credential"),
        ("Verify credentials", "credential"),
        ("Sign-in required", "credential"),
        ("Submit CVV code", "credential"),
        ("Kartennummer eingeben", "credential"),
        ("Ingresar contraseña", "credential"),
        ("Confirm payments now", "pay"),
        ("Wire transfers", "pay"),
        ("Place an order", "pay"),
        ("Unsubscribe from plan", "pay"),
        ("Pagar ahora", "pay"),
        ("Deleting selected records", "delete"),
        ("Removing account permanently", "delete"),
        ("Eliminar conversación", "delete"),
        ("Borrar mensaje", "delete"),
    ]
    for reason, expected in cases:
        cmd = parse_line("click 10 10")
        assert _classify_confirm_category(cmd, Verdict("confirm", reason), s) == expected, reason

    # ax_focus secure field classifies as credential even on Return in messaging app
    s.state["ax_focus"] = {"role": "AXSecureTextField", "title": "Passcode"}
    assert _classify_confirm_category(parse_line("press return"), Verdict("confirm", "risk 0.8"), s) == "credential"
    s.state.pop("ax_focus", None)

    # Bare Return in messaging app ONLY falls back to "send" for the exact messaging-return verdict reason
    assert _classify_confirm_category(parse_line("press return"), Verdict("confirm", "risk 0.95"), s) == "other"
    assert (
        _classify_confirm_category(
            parse_line("press return"), Verdict("confirm", "sends message on Return in messaging app"), s
        )
        == "send"
    )


# ------------------------------------------------------- bare-Return messaging surface guard
@pytest.mark.parametrize(
    "target_app, frontmost_app, cdp_tabs",
    [
        ("Messages", None, None),
        (None, "WhatsApp", None),
        (None, "Slack", None),
        (None, "Discord", None),
        (None, "Telegram", None),
        (None, "Signal", None),
        (None, "Mail", None),
        (None, "Google Chrome", [{"index": 1, "title": "Inbox - Gmail", "host": "mail.google.com", "active": True}]),
        (None, "Google Chrome", [{"index": 1, "title": "Sarah", "host": "web.whatsapp.com", "active": True}]),
        (None, "Google Chrome", [{"index": 1, "title": "DM", "host": "x.com", "active": True}]),
        (None, "Google Chrome", [{"index": 1, "title": "Chat", "host": "app.clickup.com", "active": True}]),
    ],
)
def test_wire_gate_upgrades_bare_return_on_messaging_surfaces(target_app, frontmost_app, cdp_tabs):
    s = Session(Config(provider="fake:demo", decider="local"))
    s.mode = "background"
    s.target_app = target_app
    if frontmost_app is not None:
        s.state["frontmost_app"] = frontmost_app
    if cdp_tabs is not None:
        s.state["cdp_tabs"] = cdp_tabs
    gate = WireGate(s, LocalDecider())
    cmd = parse_line("press return")

    # Core SafetyGate is NOT modified (preserves exact Rust parity):
    base_gate = SafetyGate(LocalDecider(), live=True, confirmations=True)
    assert base_gate.ordered_verdict(cmd, Verdict("allow")).action == "allow"

    # WireGate upgrades bare Return to confirm on messaging surfaces:
    v = gate.ordered_verdict(cmd, Verdict("allow"))
    assert v.action == "confirm"
    assert "messaging" in v.reason

    # Confirmations off still respects user preference:
    s.confirmations = False
    gate_off = WireGate(s, LocalDecider())
    assert gate_off.ordered_verdict(cmd, Verdict("allow")).action == "allow"


def test_wire_gate_leaves_non_messaging_return_allowed():
    s = Session(Config(provider="fake:demo", decider="local"))
    s.mode = "background"
    s.state["frontmost_app"] = "TextEdit"
    # Even if Chrome has an active WhatsApp tab in cdp_tabs, TextEdit is NOT a browser!
    s.state["cdp_tabs"] = [{"index": 1, "title": "Sarah", "host": "web.whatsapp.com", "active": True}]
    gate = WireGate(s, LocalDecider())
    assert gate.ordered_verdict(parse_line("press return"), Verdict("allow")).action == "allow"
    assert gate.ordered_verdict(parse_line("hold return"), Verdict("allow")).action == "allow"


def test_wire_gate_covers_hold_return_and_exempts_verified_search_field():
    s = Session(Config(provider="fake:demo", decider="local"))
    s.mode = "background"
    s.state["frontmost_app"] = "Slack"
    gate = WireGate(s, LocalDecider())

    # hold return is also upgraded to confirm on messaging surfaces
    v_hold = gate.ordered_verdict(parse_line("hold return"), Verdict("allow"))
    assert v_hold.action == "confirm"
    assert v_hold.reason == "sends message on Return in messaging app"

    # Stale AXSearchField focus fails closed (still confirms)
    s.serial = 2
    s.focus_moved_serial = 2
    s.focus_moved_t = time.monotonic()
    s.state_t = s.focus_moved_t + 0.1  # < FOCUS_REPORT_LAG_S
    s.state["ax_focus"] = {"role": "AXSearchField", "title": "Search Slack", "after_cmd": "c_000000000002"}
    assert gate.ordered_verdict(parse_line("press return"), Verdict("allow")).action == "confirm"

    # Fresh verified AXSearchField focus exempts bare Return from messaging send guard
    s.state_t = s.focus_moved_t + FOCUS_REPORT_LAG_S + 0.5
    assert gate.ordered_verdict(parse_line("press return"), Verdict("allow")).action == "allow"
    assert gate.ordered_verdict(parse_line("hold return"), Verdict("allow")).action == "allow"


# ------------------------------------------------------- draft preview & rich confirm.request
def test_confirm_request_carries_draft_preview_and_skips_secure_fields():
    async def run():
        ws = FakeWS()
        s = Session(Config(provider="fake:demo", decider="local"), ws=ws)
        s.mode = "background"
        s.modes = {"dry-run", "background"}
        s.state["frontmost_app"] = "Google Chrome"
        s.state["cdp_tabs"] = [
            {"index": 1, "title": "Sarah - WhatsApp", "host": "web.whatsapp.com", "active": True}
        ]
        s.ring.push(Frame(_jpeg(), 128, 96, s.clock.now()))

        s.local = True
        s.serial = 1
        s.cmd_id = "c_000000000001"
        sink = WireSink(s)

        # 1. Unknown/stale ax_focus fails closed: must NOT record _last_draft_text
        await sink.execute(parse_line('type "unverified-focus-secret"'), s.ring.newest())
        assert s._last_draft_text == ""

        # 2. Fresh verified non-secure TEXT_ROLES focus in messaging surface records draft (up to 280 chars!)
        s.state_t = time.monotonic() + FOCUS_REPORT_LAG_S + 1.0
        s.state["ax_focus"] = {"role": "AXTextArea", "title": "Message", "after_cmd": "c_000000000001"}
        long_msg = "A" * 250
        await sink.execute(parse_line(f'type "{long_msg}"'), s.ring.newest())
        assert len(s._last_draft_text) == 250  # not prematurely clipped at 200

        # 3. Secure field MUST clear _last_draft_text
        s.state["ax_focus"] = {"role": "AXSecureTextField", "title": "Password", "after_cmd": "c_000000000001"}
        await sink.execute(parse_line('type "super-secret-password"'), s.ring.newest())
        assert s._last_draft_text == ""

        # 4. Draft containing secrets/PAN is scrubbed before storing & emitting
        s.state["ax_focus"] = {"role": "AXTextArea", "title": "Message", "after_cmd": "c_000000000001"}
        await sink.execute(
            parse_line('type "I will be 10 minutes late card 4111-1111-1111-1111 key sk-live1234567890"'),
            s.ring.newest(),
        )
        assert "4111" not in s._last_draft_text
        assert "sk-live1234567890" not in s._last_draft_text
        assert "[redacted]" in s._last_draft_text

        # Re-type clean draft for confirm.request verification
        await sink.execute(parse_line('type "I will be 10 minutes late"'), s.ring.newest())
        assert s._last_draft_text == "I will be 10 minutes late"
        s.state.pop("ax_focus", None)

        # Trigger WireGate.ask for bare Return on WhatsApp
        s.local = False
        s.cmd_id = "c_000000000002"
        gate = WireGate(s, LocalDecider())
        cmd = parse_line("press return")
        verdict = gate.ordered_verdict(cmd, Verdict("allow"))
        assert verdict.action == "confirm"

        ask_task = asyncio.create_task(gate.ask(cmd, verdict))
        for _ in range(50):
            if s._pending_confirm is not None:
                break
            await asyncio.sleep(0.01)
        assert s._pending_confirm is not None
        assert s._pending_confirm[1] == "send"

        # Approve via wake voice!
        await s._handle_wake_transcript("hey freefall send it")
        approved = await asyncio.wait_for(ask_task, 2)
        assert approved is True
        # Send confirmation clears _last_draft_text
        assert s._last_draft_text == ""

        req = next(e["data"] for e in ws.sent if e["type"] == "confirm.request")
        assert req["category"] == "send"
        assert req["app"] == "Google Chrome"
        assert req["recipient"] == "Sarah - WhatsApp"
        assert req["preview_text"] == "I will be 10 minutes late"

        # 5. Non-send categories must NOT populate recipient, and open/non-messaging clear _last_draft_text
        cat, _, rec, prev = _confirm_metadata(
            parse_line('type "sk-secret123456789"'), Verdict("confirm", "delete item"), s
        )
        assert cat == "delete"
        assert rec is None
        assert prev is None  # unknown ax_focus fails closed

        # 6. Non-messaging app never records draft, and open clears draft
        s.local = True
        s.state["ax_focus"] = {"role": "AXTextArea", "title": "Message", "after_cmd": "c_000000000001"}
        await sink.execute(parse_line('type "hello there"'), s.ring.newest())
        assert s._last_draft_text == "hello there"
        await sink.execute(parse_line('open "Safari"'), s.ring.newest())
        assert s._last_draft_text == ""

        s.state["frontmost_app"] = "TextEdit"
        await sink.execute(parse_line('type "private notes"'), s.ring.newest())
        assert s._last_draft_text == ""

        await s.close()

    asyncio.run(run())


def test_session_brain_escalation_emits_hydrogen_tier_label():
    async def run():
        ws = FakeWS()
        cfg = Config(provider="fake:fast", escalation_provider="fake:deep", decider="local")
        s = Session(cfg, ws=ws)
        s.ring.push(Frame(_jpeg(), 128, 96, s.clock.now()))
        b = s.brain(planning=True, model=FakeProvider("fast", 'done "ok"\n'))
        b._escalation_provider = lambda: FakeProvider("deep", 'done "ok"\n')
        assert b._escalate("multi_turn") is True
        assert s.status == "Working"
        await asyncio.sleep(0.02)
        labels = [
            e["data"]
            for e in ws.sent
            if e["type"] == "computer.label.updated" and e["data"].get("model_tier") == "hydrogen"
        ]
        assert labels
        assert labels[-1]["label"] == "Working"
        assert labels[-1]["detail"] == "Escalated to deeper model"

        # Dynamic tier derivation: ollama -> local, flash -> flash
        b2 = s.brain(planning=True, model=FakeProvider("fast", 'done "ok"\n'))
        p_local = FakeProvider("local", 'done "ok"\n')
        p_local.name = "ollama:qwen3-vl:8b"
        b2._escalation_provider = lambda: p_local
        assert b2._escalate("multi_turn") is True
        await asyncio.sleep(0.02)
        assert any(
            e["type"] == "computer.label.updated" and e["data"].get("model_tier") == "local" for e in ws.sent
        )
        await s.close()

    asyncio.run(run())


# ------------------------------------------------------- Live hands-free voice confirmation
def test_match_live_voice_confirm_phrases_and_category_gating():
    # Rejections always win (checked first), even when containing approve words
    for phrase in (
        "cancel",
        "never mind",
        "nevermind",
        "no, don't send it",
        "no, don't do it",
        "nope",
        "nah",
        "stop",
        "abort",
        "reject",
        "deny",
        "skip",
        "don't",
        "do not",
        "don't quit",
        "forget it",
        "wait",
        "uh, skyfall, cancel",
        "okay, no, don't send it",
    ):
        for cat in ("send", "quit", "delete", "other", "pay", "credential"):
            assert _match_live_voice_confirm(phrase, cat) is False, (phrase, cat)

    # Strict explicit phrases approve ALL categories including pay & credential
    for phrase in (
        "yes, do it",
        "yeah, do it",
        "approve",
        "confirm",
        "proceed",
        "yes, confirm",
        "yes, approve",
        "uh, hey skyfall, yes, do it!",
    ):
        for cat in ("send", "quit", "delete", "other", "pay", "credential"):
            assert _match_live_voice_confirm(phrase, cat, wake_words=("hey skyfall", "skyfall")) is True, (phrase, cat)

    # Custom wake word stripping works
    assert _match_live_voice_confirm("Hey Jarvis, yes, do it", "pay", wake_words=("hey jarvis", "jarvis")) is True

    # General & category-scoped phrases approve their appropriate non-payment categories,
    # and NEVER accidentally approve pay/credential (especially "close it"!)
    for phrase in ("yes, go ahead", "go ahead", "do it", "yes, please", "go for it", "okay, yes, go ahead"):
        for cat in ("send", "quit", "delete", "other"):
            assert _match_live_voice_confirm(phrase, cat) is True, (phrase, cat)
        for cat in ("pay", "credential"):
            assert _match_live_voice_confirm(phrase, cat) is None, (phrase, cat)

    assert _match_live_voice_confirm("send it", "send") is True
    assert _match_live_voice_confirm("send it", "pay") is None
    assert _match_live_voice_confirm("close it", "quit") is True
    assert _match_live_voice_confirm("close it", "pay") is None
    assert _match_live_voice_confirm("close it", "credential") is None

    # Short bare affirmatives approve non-pay/non-credential categories only
    for phrase in ("yes", "yeah", "yep", "yup", "sure", "ok, do it", "okay, do it", "um, yes"):
        for cat in ("send", "quit", "delete", "other"):
            assert _match_live_voice_confirm(phrase, cat) is True, (phrase, cat)
        for cat in ("pay", "credential"):
            assert _match_live_voice_confirm(phrase, cat) is None, (phrase, cat)

    # Unrelated chatter / bare filler must never resolve
    for chatter in ("", "   ", "okay", "ok", "make sure it looks right", "what is on screen", "I'm not sure"):
        assert _match_live_voice_confirm(chatter, "send") is None, chatter


def test_live_voice_confirm_end_to_end_guard_and_resolution():
    async def run():
        ws = FakeWS()
        cfg = Config(provider="fake:demo", decider="local", live_provider="fake:fixture")
        s = Session(cfg, ws=ws)
        s.mode = "background"
        s.modes = {"dry-run", "background"}
        s.capabilities = {"confirm.persistent"}
        s.state["frontmost_app"] = "WhatsApp"
        s.ring.push(Frame(_jpeg(), 128, 96, s.clock.now(), seq=1))

        agent = LiveAgent(s, FakeLiveBackend(), Resolver(None, None, s.ring.newest), LocalDecider())
        s.live = agent
        gate = WireGate(s, LocalDecider())

        # 1. Approve via final transcript_in after 0.35s guard; verify Reply Card prompt & persistent wire flag
        s.cmd_id = "c_000000000001"
        cmd_send = parse_line("press return")
        verdict_send = gate.ordered_verdict(cmd_send, Verdict("allow"))
        assert verdict_send.action == "confirm"

        ask_task = asyncio.create_task(gate.ask(cmd_send, verdict_send))
        for _ in range(50):
            if s._pending_confirm is not None:
                break
            await asyncio.sleep(0.01)
        assert s._pending_confirm is not None

        # Verify Reply Card verbal confirmation question emitted before confirm.request
        agent_prompts = [
            e["data"] for e in ws.sent if e["type"] == "live.transcript" and e["data"].get("role") == "agent"
        ]
        assert agent_prompts
        assert "I have this ready:" in agent_prompts[-1]["text"]
        assert 'Say "yes, do it" or "cancel".' in agent_prompts[-1]["text"]
        assert agent_prompts[-1]["final"] is True

        # Verify confirm.request disables 10s Mac pill auto-deny (countdown_s=0, persistent=True)
        req = next(e["data"] for e in ws.sent if e["type"] == "confirm.request")
        assert req["countdown_s"] == 0
        assert req["persistent"] is True

        # Anti-self-approve guard (<0.35s after opened_t): must NOT resolve yet!
        await agent._on_event(LiveEvent("transcript_in", text="yes, do it", final=True))
        assert not ask_task.done()

        # Backdate opened_t past 0.35s and speak "yes, do it" -> resolves True!
        key, cat, fut, _ = s._pending_confirm
        s._pending_confirm = (key, cat, fut, time.monotonic() - 1.0)
        await agent._on_event(LiveEvent("transcript_in", text="yes, do it", final=True))
        assert await asyncio.wait_for(ask_task, 2) is True

        # 2. Approve via streaming transcript_in (final=False) + activity(active=False)
        s.cmd_id = "c_000000000002"
        ask_task2 = asyncio.create_task(gate.ask(cmd_send, verdict_send))
        for _ in range(50):
            if s._pending_confirm is not None:
                break
            await asyncio.sleep(0.01)
        assert s._pending_confirm is not None
        key2, cat2, fut2, _ = s._pending_confirm
        s._pending_confirm = (key2, cat2, fut2, time.monotonic() - 1.0)

        await agent._on_event(LiveEvent("activity", active=True))
        await agent._on_event(LiveEvent("transcript_in", text="yes, do it", final=False))
        assert not ask_task2.done()
        await agent._on_event(LiveEvent("activity", active=False))
        assert await asyncio.wait_for(ask_task2, 2) is True

        # 3. Reject via "cancel" -> resolves False!
        s.cmd_id = "c_000000000003"
        ask_task3 = asyncio.create_task(gate.ask(cmd_send, verdict_send))
        for _ in range(50):
            if s._pending_confirm is not None:
                break
            await asyncio.sleep(0.01)
        assert s._pending_confirm is not None
        key3, cat3, fut3, _ = s._pending_confirm
        s._pending_confirm = (key3, cat3, fut3, time.monotonic() - 1.0)

        await agent._on_event(LiveEvent("transcript_in", text="cancel", final=True))
        assert await asyncio.wait_for(ask_task3, 2) is False

        s.live = None
        await s.close()

    asyncio.run(run())


def test_stale_after_approval_allows_quit_chord_on_pixel_change_in_same_app():
    f_before = Frame(_jpeg(128, 96, "white"), 128, 96, 1.0, seq=1, meta={"display": 1})
    f_changed = Frame(_jpeg(128, 96, "black"), 128, 96, 5.0, seq=2, meta={"display": 1})
    pre = {
        "frontmost_app": "WhatsApp",
        "ax_focus": {"role": "AXTextArea", "title": "Message"},
        "target_app": None,
        "cdp_tab": None,
    }
    post_same_app_diff_focus = {
        "frontmost_app": "WhatsApp",
        "ax_focus": {"role": "AXScrollArea", "title": "Chat list"},
        "target_app": None,
        "cdp_tab": None,
    }
    post_diff_app = {
        "frontmost_app": "Finder",
        "ax_focus": {"role": "AXTextArea", "title": "Message"},
        "target_app": None,
        "cdp_tab": None,
    }

    cmd_quit = parse_line("press cmd+q")
    # Same frontmost app: pixel changes and focus changes must NOT mark approved cmd+q as stale
    assert stale_after_approval(cmd_quit, f_before, f_changed, pre, post_same_app_diff_focus, None) is False
    # Different frontmost app: MUST still reject as stale so we never quit the wrong app!
    assert stale_after_approval(cmd_quit, f_before, f_before, pre, post_diff_app, None) is True
