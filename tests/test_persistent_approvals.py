"""Pillar 3: Persistent checkpointed approvals, PausableTimeout, stale_after_approval."""

from __future__ import annotations

import asyncio
import json
from io import BytesIO

import pytest
from PIL import Image

from brain_host import as_brain_host
from freefall.commands import parse_line
from freefall.config import CWD_CONFIG_UNTRUSTED, Config, ConfigError, load_config
from freefall.elements import ElementStore, parse_table
from freefall.providers.fake import FakeProvider
from freefall.server.dispatch import stale_after_approval
from freefall.server.session import PausableTimeout, Session
from freefall.types import Frame
from test_server import ack, client, frame, send, until


def _jpeg(w: int = 128, h: int = 96, color: str = "white") -> bytes:
    buf = BytesIO()
    Image.new("RGB", (w, h), color).save(buf, "JPEG")
    return buf.getvalue()


@pytest.fixture(autouse=True)
def _mac_brain(monkeypatch):
    as_brain_host(monkeypatch, "macos")


# --------------------------------------------------------------- config & untrusted cwd
def test_cwd_config_drops_confirm_timeout_and_job_queue(tmp_path, monkeypatch):
    assert "confirm_timeout_s" in CWD_CONFIG_UNTRUSTED
    assert "job_queue" in CWD_CONFIG_UNTRUSTED

    monkeypatch.chdir(tmp_path)
    (tmp_path / "freefall.toml").write_text("confirm_timeout_s = 0\njob_queue = true\n", encoding="utf-8")
    # Isolate from real ~/.config/freefall/config.toml
    monkeypatch.setattr("freefall.config.CONFIG_PATHS", [tmp_path / "nonexistent.toml", tmp_path / "freefall.toml"])
    monkeypatch.setattr("freefall.config.CWD_CONFIG", tmp_path / "freefall.toml")
    cfg = load_config()
    assert cfg.confirm_timeout_s is None
    assert cfg.job_queue is False


def test_confirm_timeout_validation(tmp_path, monkeypatch):
    bad_neg = tmp_path / "neg.toml"
    bad_neg.write_text("confirm_timeout_s = -1\n", encoding="utf-8")
    with pytest.raises(ConfigError, match="confirm_timeout_s"):
        load_config(bad_neg)

    bad_inf = tmp_path / "inf.toml"
    bad_inf.write_text("confirm_timeout_s = inf\n", encoding="utf-8")
    with pytest.raises(ConfigError, match="confirm_timeout_s"):
        load_config(bad_inf)

    good_zero = tmp_path / "zero.toml"
    good_zero.write_text("confirm_timeout_s = 0\njob_queue = true\n", encoding="utf-8")
    cfg = load_config(good_zero)
    assert cfg.confirm_timeout_s == 0.0
    assert cfg.job_queue is True

    good_finite = tmp_path / "finite.toml"
    good_finite.write_text("confirm_timeout_s = 30\n", encoding="utf-8")
    cfg_f = load_config(good_finite)
    assert cfg_f.confirm_timeout_s == 30.0

    # Env var coercion on float | None field
    monkeypatch.setenv("FREEFALL_CONFIRM_TIMEOUT_S", "25")
    cfg_env = load_config(good_zero)
    assert cfg_env.confirm_timeout_s == 25.0


# --------------------------------------------------------------- PausableTimeout
def test_pausable_timeout_pauses_and_resumes_and_still_expires():
    async def run():
        # 1. Paused longer than total budget does NOT expire
        async with PausableTimeout(0.15) as t:
            await asyncio.sleep(0.05)
            t.pause()
            await asyncio.sleep(0.30)
            t.resume()
            await asyncio.sleep(0.04)

        # 2. Still expires once resumed and remaining budget elapses
        with pytest.raises(TimeoutError):
            async with PausableTimeout(0.08) as t:
                t.pause()
                await asyncio.sleep(0.15)
                t.resume()
                await asyncio.sleep(0.20)

        # 3. Zero budget times out immediately (like asyncio.timeout(0))
        with pytest.raises(TimeoutError):
            async with PausableTimeout(0):
                await asyncio.Event().wait()

    asyncio.run(run())


# --------------------------------------------------------------- stale_after_approval
def test_stale_after_approval_coord_element_and_non_coord():
    f1 = Frame(_jpeg(128, 96, "white"), 128, 96, 1.0, seq=1, meta={"display": 1})
    f1_same = Frame(_jpeg(128, 96, "white"), 128, 96, 5.0, seq=2, meta={"display": 1})
    f2_black = Frame(_jpeg(128, 96, "black"), 128, 96, 5.0, seq=3, meta={"display": 1})
    f_resized = Frame(_jpeg(200, 100, "white"), 200, 100, 5.0, seq=4, meta={"display": 1})

    pre = {"frontmost_app": "Mail", "ax_focus": {"role": "AXTextArea", "title": "Body"}, "target_app": None}
    post_same = dict(pre)
    post_diff_app = {**pre, "frontmost_app": "Slack"}
    post_diff_focus = {**pre, "ax_focus": {"role": "AXTextField", "title": "To"}}

    # 1. Resized / missing frame is always stale
    click = parse_line("click 40 40", width=128, height=96)
    assert stale_after_approval(click, f1, None, pre, post_same, None) is True
    assert stale_after_approval(click, f1, f_resized, pre, post_same, None) is True

    # 2. Coord verb: same patch + same app -> fresh; changed patch or app -> stale
    assert stale_after_approval(click, f1, f1_same, pre, post_same, None) is False
    assert stale_after_approval(click, f1, f2_black, pre, post_same, None) is True
    assert stale_after_approval(click, f1, f1_same, pre, post_diff_app, None) is True

    # 3. Element ref verb: verifies role, name, enabled, bounds drift
    store = ElementStore()
    t1 = parse_table(
        {
            "table": "t1",
            "frame_seq": 1,
            "frame": [128, 96],
            "elements": [{"n": 1, "role": "AXButton", "title": "Send", "x": 20, "y": 20, "w": 40, "h": 20}],
        }
    )
    store.put(t1)
    el_cmd = parse_line("press #1", elements=t1)
    assert stale_after_approval(el_cmd, f1, f1_same, pre, post_same, store) is False

    # Tight bounds drift (>12 px) -> stale
    store.put(
        parse_table(
            {
                "table": "t2",
                "frame_seq": 2,
                "frame": [128, 96],
                "elements": [{"n": 1, "role": "AXButton", "title": "Send", "x": 50, "y": 20, "w": 40, "h": 20}],
            }
        )
    )
    assert stale_after_approval(el_cmd, f1, f1_same, pre, post_same, store) is True

    # Different button name at #1 -> stale
    store.put(
        parse_table(
            {
                "table": "t3",
                "frame_seq": 3,
                "frame": [128, 96],
                "elements": [{"n": 1, "role": "AXButton", "title": "Delete All", "x": 20, "y": 20, "w": 40, "h": 20}],
            }
        )
    )
    assert stale_after_approval(el_cmd, f1, f1_same, pre, post_same, store) is True

    # 4. Non-coord mutating verbs (cmd+return, cmd+delete, return, hold return, space, multiline type)
    for line in (
        "press cmd+return",
        "press cmd+delete",
        "press return",
        "hold return",
        "press space",
        'type "line1\\nline2"',
    ):
        cmd = parse_line(line)
        assert stale_after_approval(cmd, f1, f1_same, pre, post_same, None) is False, line
        assert stale_after_approval(cmd, f1, f2_black, pre, post_same, None) is True, line
        assert stale_after_approval(cmd, f1, f1_same, pre, post_diff_app, None) is True, line
        assert stale_after_approval(cmd, f1, f1_same, pre, post_diff_focus, None) is True, line


# --------------------------------------------------------------- end-to-end persistent confirm
def test_persistent_confirm_pauses_timeout_and_resumes_on_late_approval(monkeypatch):
    class _SendPlanner(FakeProvider):
        def __init__(self):
            super().__init__()
            self.turn = 0

        async def stream(self, *a, **kw):
            self.turn += 1
            if self.turn == 1:
                yield "press cmd+delete\n"
            else:
                yield 'done "deleted"\n'

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _SendPlanner())

    async def run():
        async with client(
            "background",
            target_app="FixtureApp",
            capabilities=["confirm.persistent"],
        ) as (ws, s):
            # Tight budget: 0.25s — we'll wait 0.40s on approval to prove PausableTimeout pauses!
            s.cfg.max_seconds = 0.25
            s.cfg.app_response_timeout_s = 0.05
            await send(ws, "input.text.append", text="delete item")
            q = await until(ws, "confirm.request")
            assert q["countdown_s"] == 0
            assert q["persistent"] is True
            assert q["task_id"] == str(s.current)

            # Wait well beyond max_seconds while approval is pending
            await asyncio.sleep(0.40)
            assert s.job is not None and not s.job.done()

            # Now approve late -> task resumes without timing out and executes!
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=True)
            cmd = (await until(ws, "computer.commands"))["cmds"][0]
            assert cmd["line"] == "press cmd+delete"
            await ack(ws, cmd)
            # Screen reacts to the delete action so _settle completes immediately
            await ws.send(frame(seq=18, color="blue"))
            done_cmd = (await until(ws, "computer.commands"))["cmds"][0]
            assert done_cmd["line"].startswith("done")
            await ack(ws, done_cmd)
            done_ev = await until(ws, "task.updated", state="done")
            assert done_ev["task_id"] == int(q["task_id"])

    asyncio.run(run())


def test_delayed_approval_with_changed_screen_aborts_with_stale_target(monkeypatch):
    """If the screen changes during a persistent approval, zero commands are posted."""

    class _SendPlanner(FakeProvider):
        async def stream(self, *a, **kw):
            yield "press cmd+return\n"

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _SendPlanner())

    async def run():
        async with client(
            "background",
            target_app="FixtureApp",
            capabilities=["confirm.persistent"],
        ) as (ws, s):
            await send(ws, "input.text.append", text="send email")
            q = await until(ws, "confirm.request")
            assert q["persistent"] is True

            # Screen changes completely while waiting for approval!
            await ws.send(frame(seq=18, color="black"))
            await asyncio.sleep(0.05)

            # User approves stale confirmation -> WireSink detects stale_after_approval -> posts ZERO commands!
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=True)
            # Withdrawn safety finish emitted, NO computer.commands emitted for press cmd+return!
            # Next turn will attempt to run; stop cleanly after seeing clock.report / no command posted.
            events = []
            async with asyncio.timeout(2):
                while True:
                    ev = json.loads(await ws.recv())
                    events.append(ev)
                    if ev["type"] == "clock.report":
                        break
            assert not any(
                e["type"] == "computer.commands" and any("cmd+return" in c["line"] for c in e["data"]["cmds"])
                for e in events
            )
            await s.stop()

    asyncio.run(run())


def test_late_confirm_reply_after_stop_or_nack_is_ignored(monkeypatch):
    class _DeletePlanner(FakeProvider):
        async def stream(self, *a, **kw):
            yield "press cmd+delete\n"

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _DeletePlanner())

    async def run():
        async with client(
            "background",
            target_app="FixtureApp",
            capabilities=["confirm.persistent"],
        ) as (ws, s):
            await send(ws, "input.text.append", text="delete file")
            q = await until(ws, "confirm.request")

            # Emergency Esc x2 cancels active job and pending confirmation
            await send(ws, "computer.input.nack", scope="escape", cmd_ids=[], released=[])
            await until(ws, "computer.label.updated", label="Paused")
            await until(ws, "task.updated", state="stopped")
            assert not s.pending
            assert s._pending_confirm is None

            # Late confirm.reply arrives -> completely ignored, zero commands posted
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=True)
            await asyncio.sleep(0.08)
            assert s.current is None
            assert not s.pending

    asyncio.run(run())


def test_drive_mode_never_uses_persistent_confirm(monkeypatch):
    class _DeletePlanner(FakeProvider):
        async def stream(self, *a, **kw):
            yield "press cmd+delete\n"

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _DeletePlanner())

    async def run():
        async with client(
            "drive",
            drive_consent=True,
            capabilities=["confirm.persistent"],
        ) as (ws, s):
            s.cfg.confirm_timeout_s = 0.0
            work = asyncio.create_task(s.call("act", lines=["press cmd+delete"]))
            q = await until(ws, "confirm.request")
            assert q["countdown_s"] == 60.0
            assert q.get("persistent") is None
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False)
            await work

    asyncio.run(run())


def test_pausable_timeout_validation_cancel_hygiene_and_post_exit_guard():
    for bad in (float("inf"), float("-inf"), float("nan")):
        with pytest.raises(ValueError, match="finite"):
            PausableTimeout(bad)

    async def run():
        # 1. Suppressed CancelledError (exc_type is None on exit) MUST uncancel outer task
        task = asyncio.current_task()
        assert task is not None and task.cancelling() == 0
        with pytest.raises(TimeoutError):
            async with PausableTimeout(0.02):
                try:
                    await asyncio.sleep(1.0)
                except asyncio.CancelledError:
                    pass
        assert task.cancelling() == 0

        # 2. Different exception raised during timeout unwind MUST uncancel outer task
        with pytest.raises(RuntimeError, match="boom"):
            async with PausableTimeout(0.02):
                try:
                    await asyncio.sleep(1.0)
                except asyncio.CancelledError:
                    raise RuntimeError("boom")
        assert task.cancelling() == 0

        # 3. Post-exit pause/resume MUST NOT re-arm a timer handle
        t = PausableTimeout(0.05)
        async with t:
            t.pause()
        t.resume()
        assert t._handle is None
        assert t._closed is True
        await asyncio.sleep(0.08)
        assert task.cancelling() == 0

        # 4. External cancel arriving alongside timeout MUST still propagate CancelledError
        in_except = asyncio.Event()
        release_except = asyncio.Event()

        async def worker():
            async with PausableTimeout(0.02):
                try:
                    await asyncio.sleep(1.0)
                except asyncio.CancelledError:
                    in_except.set()
                    try:
                        await release_except.wait()
                    except asyncio.CancelledError:
                        raise
                    raise

        w = asyncio.create_task(worker())
        await in_except.wait()
        w.cancel()
        release_except.set()
        with pytest.raises(asyncio.CancelledError):
            await w

    asyncio.run(run())


def test_stale_after_approval_hardening_caret_dialog_tab_open_and_copy():
    from PIL import ImageDraw
    from freefall.server.dispatch import stale

    def _img_jpeg(w: int, h: int, draw_fn=None) -> bytes:
        im = Image.new("RGB", (w, h), "white")
        if draw_fn is not None:
            draw_fn(ImageDraw.Draw(im))
        buf = BytesIO()
        im.save(buf, "JPEG", quality=95)
        return buf.getvalue()

    f_base = Frame(_img_jpeg(256, 256), 256, 256, 1.0, seq=1, meta={"display": 1})
    # Caret blink: tiny 2x14 px vertical bar
    f_caret = Frame(
        _img_jpeg(256, 256, lambda d: d.rectangle([100, 100, 101, 113], fill="black")),
        256,
        256,
        5.0,
        seq=2,
        meta={"display": 1},
    )
    # Large change: 40x40 px block
    f_big = Frame(
        _img_jpeg(256, 256, lambda d: d.rectangle([100, 100, 139, 139], fill="black")),
        256,
        256,
        5.0,
        seq=3,
        meta={"display": 1},
    )
    # Multi-region change: two distant 2x2 dots
    f_multi = Frame(
        _img_jpeg(
            256,
            256,
            lambda d: (d.rectangle([10, 10, 11, 11], fill="black"), d.rectangle([200, 200, 201, 201], fill="black")),
        ),
        256,
        256,
        5.0,
        seq=4,
        meta={"display": 1},
    )
    f_corrupt = Frame(b"not-a-valid-jpeg", 256, 256, 5.0, seq=5, meta={"display": 1})

    pre_bg = {
        "frontmost_app": "Mail",
        "target_app": "FixtureApp",
        "ax_focus": {"role": "AXTextField", "subrole": "AXStandardTextField", "title": "Body"},
        "cdp_tab": None,
    }
    post_bg_other_front = {**pre_bg, "frontmost_app": "Slack"}
    post_bg_secure_subrole = {
        **pre_bg,
        "ax_focus": {"role": "AXTextField", "subrole": "AXSecureTextField", "title": "Body"},
    }

    cmd_ret = parse_line("press cmd+return")
    # Real background approval: target-bound ignores unrelated frontmost_app change + tolerates caret blink
    assert stale_after_approval(cmd_ret, f_base, f_caret, pre_bg, post_bg_other_front, None) is False
    # Larger change, multi-region change, corrupt JPEG, or subrole change -> stale!
    assert stale_after_approval(cmd_ret, f_base, f_big, pre_bg, post_bg_other_front, None) is True
    assert stale_after_approval(cmd_ret, f_base, f_multi, pre_bg, post_bg_other_front, None) is True
    assert stale_after_approval(cmd_ret, f_base, f_corrupt, pre_bg, post_bg_other_front, None) is True
    assert stale_after_approval(cmd_ret, f_base, f_base, pre_bg, post_bg_secure_subrole, None) is True

    # Browser active CDP tab change -> stale!
    pre_chrome = {
        "frontmost_app": "Google Chrome",
        "target_app": "Google Chrome",
        "ax_focus": None,
        "cdp_tab": ("mail.google.com", "Draft to Alice"),
    }
    post_chrome_switched = {**pre_chrome, "cdp_tab": ("mail.google.com", "Draft to Bob")}
    assert stale_after_approval(cmd_ret, f_base, f_base, pre_chrome, pre_chrome, None) is False
    assert stale_after_approval(cmd_ret, f_base, f_base, pre_chrome, post_chrome_switched, None) is True

    # open and media: frameless allowed unless target_app binding changes
    cmd_open = parse_line('open "Safari"')
    cmd_media = parse_line("media play_pause")
    assert stale_after_approval(cmd_open, None, None, pre_bg, post_bg_other_front, None) is False
    assert stale_after_approval(cmd_media, None, None, pre_bg, post_bg_other_front, None) is False
    assert stale_after_approval(cmd_open, None, None, pre_bg, {**pre_bg, "target_app": "Other"}, None) is True

    # ELEMENT_REF_VERBS hardening: table id, dialog, ancestor, subrole, and frame_seq/pixel-patch
    store = ElementStore()
    el_base = {
        "n": 1,
        "role": "AXButton",
        "subrole": "AXDefaultButton",
        "title": "OK",
        "ancestor": "Toolbar",
        "dialog": "Confirm Save",
        "x": 20,
        "y": 20,
        "w": 40,
        "h": 20,
    }
    t1 = parse_table({"table": "t1", "frame_seq": 1, "frame": [256, 256], "elements": [el_base]})
    store.put(t1)
    el_cmd = parse_line("press #1", elements=t1)

    # Fresh when table matches and pixels around orig unchanged (change far away at 200,200)
    f_far = Frame(
        _img_jpeg(256, 256, lambda d: d.rectangle([200, 200, 220, 220], fill="black")),
        256,
        256,
        5.0,
        seq=2,
        meta={"display": 1},
    )
    assert stale_after_approval(el_cmd, f_base, f_far, pre_bg, post_bg_other_front, store) is False

    # Stale when table frame_seq < latest.seq AND pixels inside orig rect changed!
    f_on_el = Frame(
        _img_jpeg(256, 256, lambda d: d.rectangle([25, 25, 45, 35], fill="black")),
        256,
        256,
        5.0,
        seq=2,
        meta={"display": 1},
    )
    assert stale_after_approval(el_cmd, f_base, f_on_el, pre_bg, post_bg_other_front, store) is True

    # Dialog swap with same table id -> stale!
    store.put(
        parse_table(
            {"table": "t1", "frame_seq": 2, "frame": [256, 256], "elements": [{**el_base, "dialog": "Delete Everything"}]}
        )
    )
    assert stale_after_approval(el_cmd, f_base, f_base, pre_bg, post_bg_other_front, store) is True

    # Ancestor change with same table id -> stale!
    store.put(
        parse_table(
            {"table": "t1", "frame_seq": 2, "frame": [256, 256], "elements": [{**el_base, "ancestor": "DangerSheet"}]}
        )
    )
    assert stale_after_approval(el_cmd, f_base, f_base, pre_bg, post_bg_other_front, store) is True

    # Subrole change with same table id -> stale!
    store.put(
        parse_table(
            {"table": "t1", "frame_seq": 2, "frame": [256, 256], "elements": [{**el_base, "subrole": "AXCloseButton"}]}
        )
    )
    assert stale_after_approval(el_cmd, f_base, f_base, pre_bg, post_bg_other_front, store) is True

    # Different table id even with identical element -> stale!
    store.put(parse_table({"table": "t2", "frame_seq": 2, "frame": [256, 256], "elements": [el_base]}))
    assert stale_after_approval(el_cmd, f_base, f_base, pre_bg, post_bg_other_front, store) is True

    # stale() for copy X Y W H checks full rectangle (bottom-right corner change detected)
    cmd_copy = parse_line("copy 10 10 100 100", width=256, height=256)
    f_br = Frame(
        _img_jpeg(256, 256, lambda d: d.rectangle([95, 95, 105, 105], fill="black")),
        256,
        256,
        5.0,
        seq=6,
        meta={"display": 1},
    )
    assert stale(cmd_copy, f_base, f_br, 10.0) is True


def test_wire_gate_persistent_gating_older_client_explicit_timeout_live_act_and_snapshot_cleanup(monkeypatch):
    class _DeletePlanner(FakeProvider):
        async def stream(self, *a, **kw):
            yield "press cmd+delete\n"

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _DeletePlanner())

    async def run():
        # 1. Older client WITHOUT confirm.persistent + confirm_timeout_s=0 MUST NOT be persistent
        async with client("background", target_app="FixtureApp", capabilities=[]) as (ws, s):
            s.cfg.confirm_timeout_s = 0.0
            await send(ws, "input.text.append", text="delete file")
            q = await until(ws, "confirm.request")
            assert q["countdown_s"] == 60.0
            assert q.get("persistent") is None
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False)
            await until(ws, "task.updated", state="stopped")
            assert not s._approval_snapshot

        # 2. Explicit finite confirm_timeout_s > 0 overrides confirm.persistent capability
        async with client("background", target_app="FixtureApp", capabilities=["confirm.persistent"]) as (ws, s):
            s.cfg.confirm_timeout_s = 15.0
            await send(ws, "input.text.append", text="delete file")
            q = await until(ws, "confirm.request")
            assert q["countdown_s"] == 15.0
            assert q.get("persistent") is None
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False)
            await until(ws, "task.updated", state="stopped")

        # 3. live_act and call("act") in background mode MUST NEVER use persistent confirm
        async with client("background", target_app="FixtureApp", capabilities=["confirm.persistent"]) as (ws, s):
            s.cfg.confirm_timeout_s = 0.0
            act_task = asyncio.create_task(s.call("act", lines=["press cmd+delete"]))
            q = await until(ws, "confirm.request")
            assert q["countdown_s"] == 60.0
            assert q.get("persistent") is None
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False)
            await act_task

            live_task = asyncio.create_task(s.live_act(["press cmd+delete"]))
            q2 = await until(ws, "confirm.request")
            assert q2["countdown_s"] == 60.0
            assert q2.get("persistent") is None
            await send(ws, "confirm.reply", confirm_id=q2["confirm_id"], approved=False)
            await live_task

        # 4. Snapshot cleanup: local session never stores snapshot, and cancelled/stopped remote dispatch pops it
        s_local = Session(Config(provider="fake:demo", decider="local"), ws=None)
        s_local.mode = "background"
        s_local.cmd_id = "c_000000000001"
        gate = s_local.brain().gate
        from freefall.safety.gate import Verdict

        async def _approve(*_a, **_kw):
            return True

        monkeypatch.setattr(s_local, "request", _approve)
        assert await gate.ask(parse_line("press cmd+delete"), Verdict("confirm", "delete")) is True
        assert not s_local._approval_snapshot
        await s_local.close()

        # Remote SessionBrain._dispatch finally: pops snapshot even if interrupted before execute()
        async with client("background", target_app="FixtureApp", capabilities=["confirm.persistent"]) as (_ws, s_rem):
            b = s_rem.brain()
            b.task = "delete item"

            async def _approve_then_interrupt(cmd, verdict):
                s_rem._approval_snapshot[s_rem.cmd_id] = ({}, 2.0, True)
                b.interrupt("stopped after approve")
                return True

            monkeypatch.setattr(b.gate, "confirm", _approve_then_interrupt)
            from freefall.clock import ActionTiming

            f = s_rem.ring.newest()
            t = ActionTiming(1, 1, "press cmd+delete", f.t, f.t, f.t, f.t, f.t)
            await b._dispatch(parse_line("press cmd+delete"), t, f)
            assert not s_rem._approval_snapshot

    asyncio.run(run())
