"""Targeted tests for Live frame-pump sync, closed-loop tool_act, AX matching,
grounder diagnostics, LocalDecider typed-body handling, and stale_after_approval."""

from __future__ import annotations

import asyncio
from io import BytesIO
from unittest.mock import AsyncMock

from PIL import Image

from freefall.commands import parse_line
from freefall.config import Config
from freefall.decide import base as q
from freefall.decide.local import LocalDecider
from freefall.live import TOOLS, match_ax
from freefall.live.agent import LiveAgent
from freefall.live.base import LiveEvent
from freefall.live.fake import FakeLiveBackend
from freefall.live.gemini import GeminiLiveBackend
from freefall.live.resolve import ProviderGrounder
from freefall.safety.gate import SafetyGate
from freefall.server.dispatch import stale_after_approval
from freefall.server.session import Session
from freefall.types import Frame


def _jpeg(w: int = 320, h: int = 180, color: str = "black") -> bytes:
    buf = BytesIO()
    Image.new("RGB", (w, h), color).save(buf, "JPEG")
    return buf.getvalue()


def _session_with_ax(cands):
    cfg = Config(provider="fake:scripted", decider="local", grounder="", live_provider="fake:fixture")
    s = Session(cfg)
    s.capabilities = {"ax.query"}
    s.ring.push(Frame(_jpeg(color="black"), 320, 180, s.clock.now(), seq=1))

    async def ax_query():
        return cands

    s.ax_query = ax_query
    return s


# ------------------------------------------------ (a) post-act force_wait & utterance dedup
def test_gemini_send_frame_passes_force_wait():
    b = GeminiLiveBackend(api_key="k")
    b.session = AsyncMock()
    b.session.send_frame = AsyncMock(return_value=True)
    f = Frame(_jpeg(), 320, 180, 1.0, seq=1)

    async def run():
        assert await b.send_frame(f) is True
        assert b.session.send_frame.await_args.kwargs == {"wait": False}
        assert await b.send_frame(f, force_wait=True) is True
        assert b.session.send_frame.await_args.kwargs == {"wait": True}

    asyncio.run(run())


def test_tool_act_pushes_post_act_frame_with_force_wait_and_reports_state():
    class SpyBackend(FakeLiveBackend):
        def __init__(self):
            super().__init__()
            self.frame_calls: list[tuple[int, bool]] = []

        async def send_frame(self, frame: Frame, note: str = "", *, force_wait: bool = False) -> bool:
            self.frame_calls.append((frame.seq, force_wait))
            return await super().send_frame(frame, note, force_wait=force_wait)

    cands = [dict(role="AXTextField", placeholder="Search", id="search-field", x=40, y=40, w=120, h=24)]

    async def run():
        s = _session_with_ax(cands)
        s.state = {
            "frontmost_app": "Google Chrome",
            "ax_focus": {"role": "AXTextField", "title": "Search"},
            "cdp_tabs": [
                {"index": 1, "host": "amazon.com", "title": "Amazon", "active": True},
                {"index": 2, "host": "github.com", "title": "GitHub", "active": False},
            ],
        }
        backend = SpyBackend()
        await s.live_start()
        try:
            agent: LiveAgent = s.live
            agent.backend = backend

            async def push_post_frame():
                await asyncio.sleep(0.11)
                s.ring.push(Frame(_jpeg(color="white"), 320, 180, s.clock.now(), seq=2))

            pusher = asyncio.create_task(push_post_frame())
            out = await agent.tool_act(['click @"search field"', 'type "headphones"'])
            await pusher
            return out, backend.frame_calls, agent.refs
        finally:
            await s.live_stop()

    out, frame_calls, refs = asyncio.run(run())
    assert out["ok"] is True
    assert out["screen_changed"] is True
    assert out["frontmost_app"] == "Google Chrome"
    assert out["focused"] == "AXTextField 'Search'"
    assert out["tabs"] == ["Amazon*", "GitHub"]
    assert out["resolved"] == [{"target": "search field", "matched": "AXTextField 'Search'", "via": "ax"}]
    assert any(seq == 2 and fw is True for seq, fw in frame_calls), frame_calls
    # Inline @"search field" must NOT pollute self.refs
    assert refs == {}


def test_tool_act_dedup_keyed_on_utterance_id_not_transcript_chunks():
    async def run():
        s = _session_with_ax([])
        await s.live_start()
        try:
            agent: LiveAgent = s.live
            # First call runs
            r1 = await agent.tool_act(["press tab"])
            assert r1["ok"] and not r1.get("deduped")
            # Late-arriving transcript_in chunk must NOT break dedup
            await agent._on_event(LiveEvent("transcript_in", text="tab please", final=True))
            r2 = await agent.tool_act(["press tab"])
            assert r2["ok"] and r2.get("deduped") is True
            # New speech activity (active=True) increments utterance_id -> allows repeat
            await agent._on_event(LiveEvent("activity", active=True))
            r3 = await agent.tool_act(["press tab"])
            assert r3["ok"] and not r3.get("deduped")
        finally:
            await s.live_stop()

    asyncio.run(run())


def test_live_agent_hides_check_tool_for_local_decider_and_cancels_find_on_interrupt():
    async def run():
        s = _session_with_ax([])
        await s.live_start()
        try:
            agent: LiveAgent = s.live
            # TOOLS constant stays intact, but LocalDecider omits "check" on connect
            assert any(t.name == "check" for t in TOOLS)
            assert "check" not in agent.backend.tools

            # Pending find task is cancelled on interrupted
            started = asyncio.Event()
            cancelled = asyncio.Event()

            async def slow_find(target="", wait_s=0.0):
                started.set()
                try:
                    await asyncio.sleep(10)
                except asyncio.CancelledError:
                    cancelled.set()
                    raise

            agent.resolver.find = slow_find  # type: ignore[method-assign]
            await agent._on_event(LiveEvent("tool_call", call_id="f1", name="find", args={"target": "Menu"}))
            await asyncio.wait_for(started.wait(), 1)
            await agent._on_event(LiveEvent("interrupted"))
            await asyncio.wait_for(cancelled.wait(), 1)
        finally:
            await s.live_stop()

    asyncio.run(run())


def test_tool_act_reuses_single_session_brain_across_batch(monkeypatch):
    async def run():
        s = _session_with_ax([])
        created = []
        real_brain = s.brain

        def spy_brain(*args, **kwargs):
            b = real_brain(*args, **kwargs)
            created.append(b)
            return b

        monkeypatch.setattr(s, "brain", spy_brain)
        await s.live_start()
        try:
            out = await s.live.tool_act(["press tab", "press escape", 'type "ok"'])
            assert out["ok"] is True
            assert len(out["done"]) == 3
            assert len(created) == 1
        finally:
            await s.live_stop()

    asyncio.run(run())


# ------------------------------------------------ (b) AX false-positive guards & grounder MISS logs
def test_match_ax_omnibox_url_does_not_hijack_site_search_bar():
    chrome_cands = [
        dict(
            role="AXTextField",
            title="Address and search bar",
            value="https://www.amazon.com/s?k=headphones",
            x=200,
            y=50,
            w=600,
            h=28,
        ),
    ]
    assert match_ax("Amazon search bar", chrome_cands) is None
    assert match_ax("search amazon", chrome_cands) is None
    assert match_ax("YouTube search box", chrome_cands) is None
    # Explicit address/url/omnibox targets still match Chrome's Omnibox
    m_addr = match_ax("address bar", chrome_cands)
    assert m_addr is not None and m_addr[0]["title"] == "Address and search bar"
    m_url = match_ax("URL bar", chrome_cands)
    assert m_url is not None and m_url[0]["title"] == "Address and search bar"
    m_omni = match_ax("omnibox", chrome_cands)
    assert m_omni is not None and m_omni[0]["title"] == "Address and search bar"


def test_match_ax_close_window_and_ambiguous_close_tie_and_subrole():
    chrome_tabs = [
        dict(role="AXButton", title="Close", id="tab-1-close", x=180, y=18, w=16, h=16),
        dict(role="AXButton", title="Close", id="tab-2-close", x=360, y=18, w=16, h=16),
        dict(role="AXButton", title="Close", id="tab-3-close", x=540, y=18, w=16, h=16),
    ]
    # "close window" keeps "window" out of STOP so it never hits Tab #1's Close button
    assert match_ax("close window", chrome_tabs) is None
    # Multiple tabs all named "Close" tie unambiguously -> return None to fall through to grounder
    assert match_ax("Close", chrome_tabs) is None
    assert match_ax("Close button", chrome_tabs) is None

    # Traffic light subrole matches when unique
    traffic_lights = [
        dict(role="AXButton", subrole="AXMinimizeButton", title="", x=40, y=14, w=12, h=12),
        dict(role="AXButton", subrole="AXFullScreenButton", title="", x=60, y=14, w=12, h=12),
    ]
    m_min = match_ax("minimize button", traffic_lights)
    assert m_min is not None and m_min[0]["subrole"] == "AXMinimizeButton"


def test_grounder_logs_miss_to_stderr(capsys):
    class StubMiss:
        coordinate_space = "norm1000"

        async def stream(self, msgs, images=None, max_tokens=0):
            yield 'say "not found"'

    g = ProviderGrounder.__new__(ProviderGrounder)
    g.spec = "gemini:gemini-3.5-flash"
    g.name = g.spec
    g.provider, g.calls, g.input_tokens, g.output_tokens = StubMiss(), 0, 0, 0
    frame = Frame(_jpeg(), 320, 180, 0.0)
    assert asyncio.run(g.locate("Amazon search box", frame)) is None
    err = capsys.readouterr().err
    assert "[grounder]" in err and "MISS" in err and "Amazon search box" in err


# ------------------------------------------------ (c) LocalDecider typed body & stale_after_approval
def test_local_decider_does_not_flag_plain_typed_text_body(monkeypatch):
    from brain_host import as_brain_host

    as_brain_host(monkeypatch, "macos")
    d = LocalDecider()

    async def score(text: str) -> float:
        ans = await d.decide([q.risk(5)], text=text)
        return ans[0].score

    # Plain single-line type with "Send" / "pay" / "delete" in the quoted string -> low risk!
    assert asyncio.run(score('Proposed action: type "Send more issues"\nTask: Direct commands')) == 0.0
    assert (
        asyncio.run(
            score(
                'Proposed action: type #3 "Send more issues"\n'
                'Target element (untrusted app text): text field "Message"'
            )
        )
        == 0.0
    )
    assert asyncio.run(score('Proposed action: type "delete draft note"\nTask: Direct commands')) == 0.0

    # Target element / dialog / task / multiline / DENY_TEXT / credentials still score high!
    assert (
        asyncio.run(
            score(
                'Proposed action: type "hello"\n'
                'Target element (untrusted app text): text field "Password"'
            )
        )
        == 4.0
    )
    assert asyncio.run(score('Proposed action: type "hello"\nTask: send Bob the report')) == 4.0
    assert asyncio.run(score('Proposed action: type "line1\\nSend"\nTask: Direct commands')) == 4.0
    assert asyncio.run(score('Proposed action: type "rm -rf /"\nTask: Direct commands')) == 4.0
    assert asyncio.run(score('Proposed action: type "my password is secret"\nTask: Direct commands')) == 4.0

    # SafetyGate with known non-secure text field target allows `type "Send more issues"` cleanly!
    gate = SafetyGate(d, platform="macos")
    v = asyncio.run(
        gate.assess(
            parse_line('type "Send more issues"'),
            None,
            "Task: Direct commands",
            targets=[{"role": "AXTextField", "title": "Message"}],
        )
    )
    assert v.action == "allow", v


def test_stale_after_approval_allows_single_line_type_across_ui_overlay_dismiss():
    f_white = Frame(_jpeg(128, 96, "white"), 128, 96, 1.0, seq=1, meta={"display": 1})
    f_black = Frame(_jpeg(128, 96, "black"), 128, 96, 5.0, seq=2, meta={"display": 1})
    pre = {
        "frontmost_app": "Google Chrome",
        "ax_focus": {"role": "AXTextArea", "title": "Message"},
        "target_app": None,
        "cdp_tab": ("web.whatsapp.com", "WhatsApp"),
    }
    post_same = dict(pre)
    post_diff_app = {**pre, "frontmost_app": "Slack"}
    post_diff_focus = {**pre, "ax_focus": {"role": "AXTextField", "title": "Search"}}
    post_diff_tab = {**pre, "cdp_tab": ("web.whatsapp.com", "Other Chat")}

    single = parse_line('type "Send more issues"')
    assert stale_after_approval(single, f_white, f_black, pre, post_same, None) is False
    assert stale_after_approval(single, f_white, f_white, pre, post_diff_app, None) is True
    assert stale_after_approval(single, f_white, f_white, pre, post_diff_focus, None) is True
    assert stale_after_approval(single, f_white, f_white, pre, post_diff_tab, None) is True

    # Multiline type & press return still require screen continuity
    multi = parse_line('type "line1\\nline2"')
    assert stale_after_approval(multi, f_white, f_black, pre, post_same, None) is True
    ret = parse_line("press return")
    assert stale_after_approval(ret, f_white, f_black, pre, post_same, None) is True


# -------------------------------- (e) post-act freshness, send-error & partial-batch sync
def test_tool_act_timeout_does_not_resend_stale_pre_frame():
    class SpyBackend(FakeLiveBackend):
        def __init__(self):
            super().__init__()
            self.frame_calls: list[tuple[int, bool]] = []

        async def send_frame(self, frame: Frame, note: str = "", *, force_wait: bool = False) -> bool:
            self.frame_calls.append((frame.seq, force_wait))
            return True

    async def run():
        s = _session_with_ax([])
        backend = SpyBackend()
        await s.live_start()
        try:
            agent: LiveAgent = s.live
            agent.backend = backend
            # Push NO new frame after the action -> wait_for times out.
            out = await agent.tool_act(["press tab"])
            return out, backend.frame_calls
        finally:
            await s.live_stop()

    out, frame_calls = asyncio.run(run())
    assert out["ok"] is True
    assert out["screen_sync"] == "pending"
    assert "screen_changed" not in out
    assert "wait" in out.get("note", "").lower()
    # Must NOT burn the 1-FPS slot re-sending the stale pre_frame (seq=1)
    assert not any(seq == 1 and fw is True for seq, fw in frame_calls), frame_calls


def test_tool_act_mid_batch_frame_is_treated_as_stale_not_fresh():
    class SpyBackend(FakeLiveBackend):
        def __init__(self):
            super().__init__()
            self.frame_calls: list[tuple[int, bool]] = []

        async def send_frame(self, frame: Frame, note: str = "", *, force_wait: bool = False) -> bool:
            self.frame_calls.append((frame.seq, force_wait))
            return True

    async def run():
        s = _session_with_ax([])
        backend = SpyBackend()
        await s.live_start()
        try:
            agent: LiveAgent = s.live
            agent.backend = backend
            step = 0

            async def live_act_with_mid_frame(lines):
                nonlocal step
                step += 1
                if step == 1:
                    # Push a mid-batch frame right after step 1 (newer than pre_frame,
                    # BEFORE step 2 runs -> stale for the completed batch!).
                    s.ring.push(Frame(_jpeg(color="white"), 320, 180, s.clock.now(), seq=2))
                    await asyncio.sleep(0.02)
                return [f"{lines[0]} (ok)"]

            s.live_act = live_act_with_mid_frame
            out = await agent.tool_act(["press tab", "press escape"])
            return out, backend.frame_calls
        finally:
            await s.live_stop()

    out, frame_calls = asyncio.run(run())
    assert out["ok"] is True
    assert out["screen_sync"] == "pending"
    assert "screen_changed" not in out
    assert "wait" in out.get("note", "").lower()
    # Mid-batch frame (seq=2) captured before step 2 must NOT be force-sent as fresh
    assert not any(seq == 2 and fw is True for seq, fw in frame_calls), frame_calls


def test_tool_act_send_frame_error_surfaces_pending_sync_and_wait_note(capsys):
    class FailingBackend(FakeLiveBackend):
        async def send_frame(self, frame: Frame, note: str = "", *, force_wait: bool = False) -> bool:
            if force_wait:
                raise RuntimeError("ws closed mid-send")
            return True

    async def run():
        s = _session_with_ax([])
        backend = FailingBackend()
        await s.live_start()
        try:
            agent: LiveAgent = s.live
            agent.backend = backend

            async def push_fresh():
                await asyncio.sleep(0.04)
                s.ring.push(Frame(_jpeg(color="white"), 320, 180, s.clock.now(), seq=2))

            pusher = asyncio.create_task(push_fresh())
            out = await agent.tool_act(["press tab"])
            await pusher
            return out
        finally:
            await s.live_stop()

    out = asyncio.run(run())
    err_log = capsys.readouterr().err
    assert out["ok"] is True
    assert out["screen_sync"] == "pending"
    assert "wait" in out.get("note", "").lower()
    assert "post-act frame send failed" in err_log


def test_tool_act_partial_batch_failure_still_refreshes_post_action_frame():
    class SpyBackend(FakeLiveBackend):
        def __init__(self):
            super().__init__()
            self.frame_calls: list[tuple[int, bool]] = []

        async def send_frame(self, frame: Frame, note: str = "", *, force_wait: bool = False) -> bool:
            self.frame_calls.append((frame.seq, force_wait))
            return True

    async def run(fail_mode: str):
        s = _session_with_ax([])
        backend = SpyBackend()
        await s.live_start()
        try:
            agent: LiveAgent = s.live
            agent.backend = backend
            calls = 0

            async def partial_live_act(lines):
                nonlocal calls
                calls += 1
                if calls == 1:
                    return [f"{lines[0]} (ok)"]
                return [f"{lines[0]} (denied: blocked)"]

            s.live_act = partial_live_act

            async def push_after_step():
                await asyncio.sleep(0.04)
                s.ring.push(Frame(_jpeg(color="white"), 320, 180, s.clock.now(), seq=2))

            pusher = asyncio.create_task(push_after_step())
            if fail_mode == "act_failed":
                out = await agent.tool_act(["press tab", "press return"])
            else:
                out = await agent.tool_act(["press tab", 'click @"nonexistent button"'])
            await pusher
            return out, backend.frame_calls
        finally:
            await s.live_stop()

    for mode in ("act_failed", "resolve_err"):
        out, frame_calls = asyncio.run(run(mode))
        assert out["ok"] is False, mode
        assert out["screen_sync"] == "synced", (mode, out)
        assert out["screen_changed"] is True, (mode, out)
        assert any(seq == 2 and fw is True for seq, fw in frame_calls), (mode, frame_calls)
