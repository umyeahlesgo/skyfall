"""Pillar 3: Async FIFO JobQueue, approval-pause queueing, dismiss, stop-drain, Wake -> Queue."""

from __future__ import annotations

import asyncio
import json
from io import BytesIO

import pytest
from PIL import Image

from brain_host import as_brain_host
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.session import Session
from freefall.tasks.queue import MAX_QUEUED_JOBS, JobQueue, QueuedJob
from freefall.types import Frame
from test_server import ack, client, frame, send, until


def _jpeg(w: int = 128, h: int = 96) -> bytes:
    buf = BytesIO()
    Image.new("RGB", (w, h), "white").save(buf, "JPEG")
    return buf.getvalue()


class _FakeWS:
    def __init__(self):
        self.sent: list[dict] = []

    async def send(self, msg):
        if isinstance(msg, str):
            self.sent.append(json.loads(msg))


@pytest.fixture(autouse=True)
def _mac_brain(monkeypatch):
    as_brain_host(monkeypatch, "macos")


# --------------------------------------------------------------- JobQueue unit tests
def test_job_queue_fifo_remove_drain_and_cap():
    q = JobQueue()
    assert not q and len(q) == 0
    for i in range(1, MAX_QUEUED_JOBS + 1):
        q.enqueue(QueuedJob(task_id=i, text=f"task {i}"))
    assert len(q) == MAX_QUEUED_JOBS
    assert q.ids() == list(range(1, MAX_QUEUED_JOBS + 1))

    with pytest.raises(ValueError, match="full"):
        q.enqueue(QueuedJob(task_id=999, text="overflow"))

    removed = q.remove(3)
    assert removed is not None and removed.task_id == 3
    assert 3 not in q
    assert q.remove(999) is None

    first = q.pop_next()
    assert first is not None and first.task_id == 1

    rest = q.drain_all()
    assert len(rest) == MAX_QUEUED_JOBS - 2
    assert not q and len(q) == 0


# --------------------------------------------------------------- FIFO execution & concurrency=1
def test_fifo_queue_runs_tasks_strictly_sequentially(monkeypatch):
    release_a = asyncio.Event()
    started: list[str] = []
    running = 0
    max_concurrent = 0

    class _OrderedPlanner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            nonlocal running, max_concurrent
            ctx = messages[-1].content
            first_line = ctx.splitlines()[0]
            running += 1
            max_concurrent = max(max_concurrent, running)
            started.append(first_line)
            try:
                if "Task A" in first_line:
                    await release_a.wait()
                yield 'done "ok"\n'
            finally:
                running -= 1

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _OrderedPlanner())

    async def run():
        async with client("dry-run", capabilities=["job.queue"]) as (ws, s):
            await send(ws, "input.text.append", text="Task A")
            ev_a = await until(ws, "task.updated", title="Task A", state="active")
            id_a = ev_a["task_id"]

            # Enqueue Task B and Task C while Task A is running
            await send(ws, "input.text.append", text="Task B")
            ev_b = await until(ws, "task.updated", title="Task B", state="queued")
            id_b = ev_b["task_id"]

            await send(ws, "input.text.append", text="Task C")
            ev_c = await until(ws, "task.updated", title="Task C", state="queued")
            id_c = ev_c["task_id"]

            assert s.job_queue.ids() == [id_b, id_c]
            assert started == ["Task: Task A"]

            # Let Task A finish -> B runs -> C runs -> finally Listening
            release_a.set()
            labels: list[str] = []
            states: list[tuple[int, str]] = []
            async with asyncio.timeout(5):
                while True:
                    ev = json.loads(await ws.recv())
                    if ev["type"] == "computer.commands":
                        for c in ev["data"]["cmds"]:
                            await ack(ws, c)
                    elif ev["type"] == "task.updated":
                        states.append((ev["data"]["task_id"], ev["data"]["state"]))
                    elif ev["type"] == "computer.label.updated":
                        labels.append(ev["data"]["label"])
                        if ev["data"]["label"] == "Listening" and (id_c, "done") in states:
                            break

            assert max_concurrent == 1
            assert started == ["Task: Task A", "Task: Task B", "Task: Task C"]
            assert (id_a, "done") in states
            assert (id_b, "active") in states and (id_b, "done") in states
            assert (id_c, "active") in states and (id_c, "done") in states
            # Listening only emitted at the end once queue is completely empty
            assert labels.count("Listening") == 1 and labels[-1] == "Listening"

    asyncio.run(run())


# --------------------------------------------------------------- approval pause + rejection advances queue
def test_queued_task_waits_during_approval_and_advances_on_rejection(monkeypatch):
    class _ApprovalPlanner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            first_line = messages[-1].content.splitlines()[0]
            if "Delete A" in first_line:
                yield "press cmd+delete\n"
            else:
                yield 'done "B done"\n'

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _ApprovalPlanner())

    async def run():
        async with client(
            "background",
            target_app="FixtureApp",
            capabilities=["confirm.persistent", "job.queue"],
        ) as (ws, s):
            await send(ws, "input.text.append", text="Delete A")
            ev_a = await until(ws, "task.updated", title="Delete A", state="active")
            q = await until(ws, "confirm.request")
            assert q["persistent"] is True

            # Enqueue Task B while Task A is paused on approval
            await send(ws, "input.text.append", text="Run B")
            ev_b = await until(ws, "task.updated", title="Run B", state="queued")
            assert s.job_queue.ids() == [ev_b["task_id"]]

            # Reject Task A -> Task A stops and Task B automatically advances & completes!
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False)
            seen_states: list[tuple[int, str]] = []
            async with asyncio.timeout(5):
                while True:
                    ev = json.loads(await ws.recv())
                    if ev["type"] == "computer.commands":
                        for c in ev["data"]["cmds"]:
                            await ack(ws, c)
                    elif ev["type"] == "task.updated":
                        seen_states.append((ev["data"]["task_id"], ev["data"]["state"]))
                        if (ev_b["task_id"], "done") in seen_states:
                            break
            assert (ev_a["task_id"], "stopped") in seen_states
            assert (ev_b["task_id"], "active") in seen_states
            assert (ev_b["task_id"], "done") in seen_states

    asyncio.run(run())


# --------------------------------------------------------------- dismiss queued vs active & stop drains all
def test_dismiss_queued_removes_only_b_and_stop_drains_all(monkeypatch):
    release_a = asyncio.Event()

    class _HoldPlanner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            first_line = messages[-1].content.splitlines()[0]
            if "Task A" in first_line:
                await release_a.wait()
            yield 'done "ok"\n'

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _HoldPlanner())

    async def run():
        async with client("dry-run", capabilities=["job.queue"]) as (ws, s):
            await send(ws, "input.text.append", text="Task A")
            ev_a = await until(ws, "task.updated", title="Task A", state="active")
            await send(ws, "input.text.append", text="Task B")
            ev_b = await until(ws, "task.updated", title="Task B", state="queued")
            await send(ws, "input.text.append", text="Task C")
            ev_c = await until(ws, "task.updated", title="Task C", state="queued")

            # Dismiss ONLY queued Task B -> A keeps running, C remains queued
            await send(ws, "task.dismiss", task_id=ev_b["task_id"])
            dismissed_b = await until(ws, "task.updated", task_id=ev_b["task_id"], state="stopped")
            assert dismissed_b["state"] == "stopped"
            assert s.current == ev_a["task_id"]
            assert s.job_queue.ids() == [ev_c["task_id"]]

            # Emergency Esc x2 stops A AND drains C (both marked stopped)
            await send(ws, "computer.input.nack", scope="escape", cmd_ids=[], released=[])
            stopped_ids: set[int] = set()
            async with asyncio.timeout(3):
                while {ev_a["task_id"], ev_c["task_id"]} - stopped_ids:
                    ev = json.loads(await ws.recv())
                    if ev["type"] == "task.updated" and ev["data"]["state"] == "stopped":
                        stopped_ids.add(ev["data"]["task_id"])
            assert not s.job_queue
            assert s.current is None

    asyncio.run(run())


def test_dismiss_active_task_advances_to_next_queued(monkeypatch):
    release_a = asyncio.Event()

    class _Planner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            first_line = messages[-1].content.splitlines()[0]
            if "Task A" in first_line:
                await release_a.wait()
            yield 'done "ok"\n'

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _Planner())

    async def run():
        async with client("dry-run", capabilities=["job.queue"]) as (ws, s):
            await send(ws, "input.text.append", text="Task A")
            ev_a = await until(ws, "task.updated", title="Task A", state="active")
            await send(ws, "input.text.append", text="Task B")
            ev_b = await until(ws, "task.updated", title="Task B", state="queued")

            # Dismiss active Task A -> A stops, Task B automatically runs!
            await send(ws, "task.dismiss", task_id=ev_a["task_id"])
            seen: list[tuple[int, str]] = []
            async with asyncio.timeout(5):
                while True:
                    ev = json.loads(await ws.recv())
                    if ev["type"] == "computer.commands":
                        for c in ev["data"]["cmds"]:
                            await ack(ws, c)
                    elif ev["type"] == "task.updated":
                        seen.append((ev["data"]["task_id"], ev["data"]["state"]))
                        if (ev_b["task_id"], "done") in seen:
                            break
            assert (ev_a["task_id"], "stopped") in seen
            assert (ev_b["task_id"], "active") in seen
            assert (ev_b["task_id"], "done") in seen

    asyncio.run(run())


# --------------------------------------------------------------- Wake -> Queue
def test_wake_enqueues_second_voice_command_while_busy_and_approval_paused(monkeypatch):
    release_a = asyncio.Event()

    class _Planner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            first_line = messages[-1].content.splitlines()[0]
            if "first task" in first_line:
                await release_a.wait()
            yield 'done "ok"\n'

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _Planner())

    async def run():
        ws = _FakeWS()
        cfg = Config(stt="fake:x", provider="fake:demo", decider="local", job_queue=True)
        s = Session(cfg, ws=ws)
        s.ring.push(Frame(_jpeg(), 128, 96, s.clock.now(), seq=1), seq=1)

        # 1. Start first voice command
        await s._handle_wake_transcript("hey freefall first task")
        assert s.current is not None
        assert s.job is not None and not s.job.done()

        # 2. Second wake voice command while busy enqueues cleanly without overwriting active label
        s.status = "Working"
        ws.sent.clear()
        await s._handle_wake_transcript("hey freefall second task")
        assert len(s.job_queue) == 1
        assert s.status == "Working"
        assert not any(e["type"] == "computer.label.updated" for e in ws.sent)

        # 3. Third wake command while approval is pending also enqueues cleanly
        fut = asyncio.get_running_loop().create_future()
        s._pending_confirm = ("c1", "send", fut, 0.0)
        await s._handle_wake_transcript("hey freefall third task")
        assert len(s.job_queue) == 2
        assert not fut.done()

        # Bare ambient text while approval is pending does NOT enqueue
        await s._handle_wake_transcript("just chatting")
        assert len(s.job_queue) == 2
        s._pending_confirm = None

        release_a.set()
        await s.stop(notify=False)
        await s.close()

    asyncio.run(run())


# --------------------------------------------------------------- non-queueable paths stay busy
def test_insert_act_set_mode_and_live_still_reject_with_busy(monkeypatch):
    release_a = asyncio.Event()

    class _HoldPlanner(FakeProvider):
        async def stream(self, *a, **kw):
            await release_a.wait()
            yield 'done "ok"\n'

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _HoldPlanner())

    async def run():
        async with client("dry-run", capabilities=["job.queue"]) as (ws, s):
            await send(ws, "input.text.append", text="Task A")
            await until(ws, "task.updated", title="Task A", state="active")

            # answer.insert still rejects busy
            with pytest.raises(ValueError, match="busy"):
                await s.insert_answer("hello")

            # call("act") still rejects busy
            with pytest.raises(ValueError, match="busy"):
                await s.call("act", lines=["click 10 10"])

            # call("set_mode") still rejects busy
            with pytest.raises(ValueError, match="busy"):
                await s.call("set_mode", mode="background")

            # Live-active session disables job_queue_enabled and rejects start() with busy
            s.live = object()
            assert s.job_queue_enabled is False
            with pytest.raises(ValueError, match="busy"):
                await s.start("Task B", user=True)
            s.live = None
            assert s.job_queue_enabled is True

            # acting=True also disables job_queue_enabled
            s.acting = True
            assert s.job_queue_enabled is False
            s.acting = False

            release_a.set()
            await s.stop()

    asyncio.run(run())


# --------------------------------------------------------------- Wave B adversarial regressions
def test_insert_and_act_reject_concurrent_start_with_busy_no_deadlock(monkeypatch):
    async def run():
        async with client("dry-run", capabilities=["job.queue"]) as (ws, s):
            # 1. Start insert_answer (blocks waiting on computer.commands ack) -> concurrent start MUST raise busy
            ins = await s.insert_answer("hello world")
            assert ins is not None
            assert s.acting is True
            assert s.current is None
            with pytest.raises(ValueError, match="busy"):
                await s.start("should not queue", user=True)
            assert len(s.job_queue) == 0
            cmd = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, cmd)
            await ins
            assert s.acting is False

            # 2. Start call("act") -> concurrent start MUST raise busy, not enqueue & deadlock
            act_task = asyncio.create_task(s.call("act", lines=['type "abc"']))
            cmd2 = (await until(ws, "computer.commands"))["cmds"][0]
            assert s.acting is True
            with pytest.raises(ValueError, match="busy"):
                await s.start("should not queue either", user=True)
            assert len(s.job_queue) == 0
            await ack(ws, cmd2)
            await act_task
            assert s.acting is False

    asyncio.run(run())


def test_task_finish_on_active_preserves_queue_and_advances(monkeypatch):
    release_a = asyncio.Event()

    class _Planner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            first_line = messages[-1].content.splitlines()[0]
            if "Task A" in first_line:
                await release_a.wait()
            yield 'done "ok"\n'

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _Planner())

    async def run():
        async with client("dry-run", capabilities=["job.queue"]) as (ws, s):
            await send(ws, "input.text.append", text="Task A")
            ev_a = await until(ws, "task.updated", title="Task A", state="active")
            await send(ws, "input.text.append", text="Task B")
            ev_b = await until(ws, "task.updated", title="Task B", state="queued")

            # task.finish on active Task A marks A done (NOT stopped) and advances to Task B!
            await send(ws, "task.finish", task_id=ev_a["task_id"])
            seen: list[tuple[int, str]] = []
            async with asyncio.timeout(5):
                while True:
                    ev = json.loads(await ws.recv())
                    if ev["type"] == "computer.commands":
                        for c in ev["data"]["cmds"]:
                            await ack(ws, c)
                    elif ev["type"] == "task.updated":
                        seen.append((ev["data"]["task_id"], ev["data"]["state"]))
                        if (ev_b["task_id"], "done") in seen:
                            break
            assert (ev_a["task_id"], "done") in seen
            assert (ev_a["task_id"], "stopped") not in seen
            assert (ev_b["task_id"], "active") in seen
            assert (ev_b["task_id"], "done") in seen

    asyncio.run(run())


def test_stop_refcount_and_escape_epoch_prevent_post_stop_zombie_launch(monkeypatch):
    release_a = asyncio.Event()

    class _Planner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            first_line = messages[-1].content.splitlines()[0]
            if "Task A" in first_line:
                await release_a.wait()
            yield 'done "ok"\n'

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _Planner())

    async def run():
        async with client("dry-run", capabilities=["job.queue"]) as (ws, s):
            await send(ws, "input.text.append", text="Task A")
            ev_a = await until(ws, "task.updated", title="Task A", state="active")
            await send(ws, "input.text.append", text="Task B")
            await until(ws, "task.updated", title="Task B", state="queued")

            # Simulate Esc x2 (stop(clear_queue=True)) landing DURING task.dismiss's stop(clear_queue=False)
            real_stop = s.stop
            esc_fired = False

            async def racing_stop(notify=True, clear_queue=True):
                nonlocal esc_fired
                if not clear_queue and not esc_fired:
                    esc_fired = True
                    # Nested stop(clear_queue=True) runs concurrently -> refcount > 1 and epoch increments!
                    t_outer = asyncio.create_task(real_stop(notify=notify, clear_queue=clear_queue))
                    await real_stop(notify=True, clear_queue=True)
                    await t_outer
                    return
                await real_stop(notify=notify, clear_queue=clear_queue)

            monkeypatch.setattr(s, "stop", racing_stop)
            await send(ws, "task.dismiss", task_id=ev_a["task_id"])
            await asyncio.sleep(0.1)
            assert s.stopping is False
            assert s._stop_depth == 0
            assert not s.job_queue
            assert s.current is None

    asyncio.run(run())


def test_emergency_voice_stop_during_pending_confirm_clears_job_queue(monkeypatch):
    class _DeletePlanner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            first_line = messages[-1].content.splitlines()[0]
            if "Delete A" in first_line:
                yield "press cmd+delete\n"
            else:
                yield 'done "B"\n'

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _DeletePlanner())

    async def run():
        async with client(
            "background",
            target_app="FixtureApp",
            capabilities=["confirm.persistent", "job.queue"],
        ) as (ws, s):
            await send(ws, "input.text.append", text="Delete A")
            ev_a = await until(ws, "task.updated", title="Delete A", state="active")
            await until(ws, "confirm.request")
            await send(ws, "input.text.append", text="Run B")
            ev_b = await until(ws, "task.updated", title="Run B", state="queued")
            assert s.job_queue.ids() == [ev_b["task_id"]]

            # Emergency spoken "stop" while confirm is pending MUST cancel BOTH confirm AND JobQueue!
            await s._handle_wake_transcript("stop")
            assert s._pending_confirm is None
            assert not s.job_queue
            assert s.current is None
            assert ev_a["task_id"] in s.stopped
            assert ev_b["task_id"] in s.stopped

    asyncio.run(run())


def test_queued_job_preserves_mode_routine_only_and_pointer_and_start_key_rejects_busy(monkeypatch):
    release_a = asyncio.Event()
    seen_modes: list[tuple[str, str]] = []
    seen_pointers: list[tuple[str, dict | None]] = []

    class _ModePlanner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            first_line = messages[-1].content.splitlines()[0]
            if "Task A" in first_line:
                await release_a.wait()
            yield 'done "ok"\n'

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: _ModePlanner())

    async def run():
        async with client(
            "background",
            target_app="FixtureApp",
            capabilities=["job.queue", "routines"],
        ) as (ws, s):
            orig_brain = s.brain

            def spy_brain(*a, **kw):
                b = orig_brain(*a, **kw)
                seen_modes.append((s.mode, b.cfg.dry_run))
                seen_pointers.append((s.mode, s.request_pointer))
                return b

            monkeypatch.setattr(s, "brain", spy_brain)

            # Register a routine
            await send(
                ws,
                "routines.set",
                routines=[
                    {
                        "name": "weekly report",
                        "plan": {
                            "request": "run weekly report",
                            "target": "FixtureApp",
                            "steps": [{"action": "press", "role": "AXButton", "label": "Run"}],
                        },
                    }
                ],
            )
            # Start Task A with explicit dry-run override + pointer (10, 20)
            await s.start("Task A", mode="dry-run", user=True, pointer={"x": 10.0, "y": 20.0})
            assert s.mode == "dry-run"
            assert s.request_pointer == {"x": 10.0, "y": 20.0}

            # start(key=...) while busy MUST NOT enqueue — raises busy
            with pytest.raises(ValueError, match="busy"):
                await s.start("Task A", key=s.current, user=True)

            # Enqueue routine_only task with pointer (50, 60): must NOT clobber active request_pointer!
            await send(ws, "input.text.append", text="run weekly report", routine_only=True, pointer={"x": 50, "y": 60})
            ev_r = await until(ws, "task.updated", title="run weekly report", state="queued")
            assert s.request_pointer == {"x": 10.0, "y": 20.0}

            # Remove the routine BEFORE Task A finishes -> queued routine_only job MUST fail, NOT call LLM!
            await send(ws, "routines.set", routines=[])

            # Enqueue Task C with no explicit mode -> inherits baseline "background" (not Task A's "dry-run")!
            await s.start("Task C", user=True, pointer={"x": 70.0, "y": 80.0})
            assert s.request_pointer == {"x": 10.0, "y": 20.0}

            release_a.set()
            seen_states: list[tuple[int, str]] = []
            async with asyncio.timeout(5):
                while True:
                    ev = json.loads(await ws.recv())
                    if ev["type"] == "computer.commands":
                        for c in ev["data"]["cmds"]:
                            await ack(ws, c)
                    elif ev["type"] == "task.updated":
                        seen_states.append((ev["data"]["task_id"], ev["data"]["state"]))
                        if ev["data"]["title"] == "Task C" and ev["data"]["state"] == "done":
                            break

            # Routine failed closed (stopped) instead of falling back to LLM
            assert (ev_r["task_id"], "stopped") in seen_states
            # Baseline mode restored cleanly to "background" for Task C and after Task C
            assert seen_modes == [("dry-run", True), ("background", False)]
            assert seen_pointers == [("dry-run", {"x": 10.0, "y": 20.0}), ("background", {"x": 70.0, "y": 80.0})]
            assert s.mode == "background"

    asyncio.run(run())


def test_session_close_teardown_order_and_finish_job_drain_and_done_skip(monkeypatch):
    async def run():
        order: list[str] = []
        s = Session(Config(provider="fake:demo", decider="local"), ws=_FakeWS())
        orig_listen = s.set_always_listen
        orig_live = s.live_stop
        orig_stop = s.stop

        async def _listen(on):
            order.append("always_listen")
            return await orig_listen(on)

        async def _live(notify=True, **kw):
            order.append("live_stop")
            return await orig_live(notify=notify, **kw)

        async def _stop(notify=True, clear_queue=True):
            order.append("stop")
            return await orig_stop(notify=notify, clear_queue=clear_queue)

        monkeypatch.setattr(s, "set_always_listen", _listen)
        monkeypatch.setattr(s, "live_stop", _live)
        monkeypatch.setattr(s, "stop", _stop)
        await s.close()
        assert order.index("always_listen") < order.index("stop")
        assert order.index("live_stop") < order.index("stop")

        # _drain_queue skips already-done tasks
        s2 = Session(Config(provider="fake:demo", decider="local"), ws=_FakeWS())
        t = s2.tasks.add("already done", activate=False, force_queued=True)
        s2.tasks.done(t.id)
        s2.job_queue.enqueue(QueuedJob(task_id=t.id, text="already done"))
        assert await s2._drain_queue() is False
        assert not s2.job_queue

        # _finish_job() re-checks and drains a job that enters queue during _finish_listening_label()
        launched: list[int] = []
        t2 = s2.tasks.add("late arrival", activate=False, force_queued=True)

        async def _fake_label():
            if not launched:
                s2.job_queue.enqueue(QueuedJob(task_id=t2.id, text="late arrival"))

        def _fake_launch(queued, task_obj):
            launched.append(task_obj.id)

        monkeypatch.setattr(s2, "_finish_listening_label", _fake_label)
        monkeypatch.setattr(s2, "_launch_queued", _fake_launch)
        await s2._finish_job()
        assert launched == [t2.id]
        assert not s2.job_queue
        await s2.close()

    asyncio.run(run())
