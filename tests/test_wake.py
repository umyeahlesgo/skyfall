"""Pillar 1: Always-on local wake phrase, follow-up window, and Live handoff."""

from __future__ import annotations

import array
import asyncio
import json
import math
import time
from io import BytesIO
from unittest.mock import AsyncMock

import pytest
from PIL import Image

from freefall.audio.wake import DEFAULT_WAKE_WORDS, WakeMatch, is_live_stop_phrase, match_wake
from freefall.cli import _config_from_args, build_parser
from freefall.config import CWD_CONFIG_UNTRUSTED, Config, ConfigError, load_config
from freefall.live.agent import LiveAgent
from freefall.live.base import LiveEvent
from freefall.live.fake import FakeLiveBackend
from freefall.server.session import HEADER, Session
from freefall.types import Frame


def _tone(seconds: float, amp: float = 0.35, rate: int = 24000) -> bytes:
    a = array.array(
        "h", (int(amp * 32767 * math.sin(2 * math.pi * 220 * i / rate)) for i in range(int(seconds * rate)))
    )
    return a.tobytes()


def _silence(seconds: float, rate: int = 24000) -> bytes:
    return b"\0" * (int(seconds * rate) * 2)


def _jpeg(w: int = 128, h: int = 96) -> bytes:
    buf = BytesIO()
    Image.new("RGB", (w, h), "white").save(buf, "JPEG")
    return buf.getvalue()


class FakeWS:
    def __init__(self):
        self.sent: list[dict] = []

    async def send(self, msg):
        if isinstance(msg, str):
            self.sent.append(json.loads(msg))


# ------------------------------------------------------- wake matching & variants
@pytest.mark.parametrize(
    "utterance, expected_cmd",
    [
        ("hey freefall open Safari", "open Safari"),
        ("Okay Freefall, pause music", "pause music"),
        ("ok freefall scroll down", "scroll down"),
        ("freefall next song", "next song"),
        # Parakeet v3 phonetic variants
        ("free fall pause music", "pause music"),
        ("hey free-fall open Notes", "open Notes"),
        ("freefull volume up", "volume up"),
        ("hey free full next track", "next track"),
        ("freefal open Spotify", "open Spotify"),
        ("prefall open Slack", "open Slack"),
        ("threefall scroll down", "scroll down"),
        ("hey three fall pause music", "pause music"),
        ("freehall mute audio", "mute audio"),
        ("free hall next song", "next song"),
        # Leading fillers
        ("um hey freefall open Safari", "open Safari"),
        ("uh so freefall pause music", "pause music"),
        ("yo please hey freefall scroll down", "scroll down"),
        # Edit-distance <= 1 on collapsed length >= 7
        ("freefoll open Safari", "open Safari"),
        ("hey freefal scroll down", "scroll down"),
    ],
)
def test_wake_matches_variants_and_fillers(utterance, expected_cmd):
    m = match_wake(utterance)
    assert m is not None, utterance
    assert m.kind == "command"
    assert m.text == expected_cmd


@pytest.mark.parametrize(
    "ambient",
    [
        "free for all tonight",
        "free for a quick chat",
        "I feel great today",
        "feel the breeze",
        "fall is my favorite season",
        "we are free all day tomorrow",
        "free call open Safari",
        "free fill open Safari",
        "free wall open Safari",
        "open Safari",
        "just talking to a colleague on Zoom",
        "[BLANK_AUDIO]",
        "",
    ],
)
def test_wake_rejects_false_positives(ambient):
    assert match_wake(ambient) is None, ambient


def test_wake_polite_only_remainder_arms_instead_of_command():
    for phrase in ("hey freefall please", "freefall please", "hey freefall um", "ok freefall uh please"):
        m = match_wake(phrase)
        assert m is not None and m.kind == "armed" and m.text == "", phrase


def test_wake_bare_arms_followup_and_dismiss_and_busy_stop():
    armed = match_wake("Hey Freefall")
    assert armed is not None and armed.kind == "armed" and armed.text == ""

    # Inside follow-up window, bare commands work without re-saying wake phrase
    cmd = match_wake("scroll down", in_followup=True)
    assert cmd is not None and cmd.kind == "command" and cmd.text == "scroll down"

    # Follow-up dismiss phrases close the window cleanly
    for phrase in ("thanks", "Thank you!", "never mind", "that's all", "all good", "cancel", "nothing"):
        d = match_wake(phrase, in_followup=True)
        assert d is not None and d.kind == "dismiss", phrase

    # Bare "stop" while busy stops the running task; while idle it is ignored
    assert match_wake("stop", busy=False) is None
    st = match_wake("stop", busy=True)
    assert st is not None and st.kind == "stop"

    # Wake-prefixed stop always yields stop
    st2 = match_wake("hey freefall stop", busy=False)
    assert st2 is not None and st2.kind == "stop"


@pytest.mark.parametrize(
    "phrase",
    [
        "hey freefall go live",
        "freefall start live",
        "ok freefall live mode",
        "hey freefall talk live",
        "freefall let's talk live",
    ],
)
def test_wake_go_live_phrases(phrase):
    m = match_wake(phrase)
    assert m is not None and m.kind == "go_live", phrase


def test_go_live_requires_wake_prefix_and_rejects_ambiguous_lets_talk():
    # Ambiguous "let's talk" must NOT trigger cloud Live streaming
    m = match_wake("freefall let's talk")
    assert m is not None and m.kind == "command"
    # Bare "go live" in follow-up must NOT start cloud Live streaming without a wake prefix
    m2 = match_wake("go live", in_followup=True)
    assert m2 is not None and m2.kind == "command"
    assert match_wake("start live", in_followup=True).kind == "command"


@pytest.mark.parametrize(
    "phrase",
    [
        "stop live",
        "exit live",
        "end live",
        "leave live",
        "back to local",
        "go back to sleep",
        "stop live mode",
        "Hey Freefall, stop live please.",
    ],
)
def test_live_stop_phrases(phrase):
    assert is_live_stop_phrase(phrase), phrase


def test_live_stop_phrase_rejects_ordinary_speech():
    assert not is_live_stop_phrase("stop the music")
    assert not is_live_stop_phrase("live coding session")
    assert is_live_stop_phrase("hey jarvis stop live", wake_words=["hey jarvis"])


def test_gemini_live_incremental_stop_live_and_watchdog_mid_speech():
    from freefall.live.gemini import GeminiLiveBackend

    async def run():
        # 1. GeminiLiveBackend emits final=True even when finished chunk has empty text
        backend = GeminiLiveBackend("gemini-4-live", api_key="test-key")
        msgs = iter(
            [
                {"serverContent": {"inputTranscription": {"text": "stop ", "finished": False}}},
                {"serverContent": {"inputTranscription": {"text": "live", "finished": False}}},
                {"serverContent": {"inputTranscription": {"text": "", "finished": True}}},
            ]
        )

        class _StubSess:
            async def recv_message(self):
                try:
                    return next(msgs)
                except StopIteration:
                    from freefall.providers.gemini_live import ProviderError

                    raise ProviderError("eof")

        backend.session = _StubSess()
        evs = [ev async for ev in backend.events() if ev.kind == "transcript_in"]
        assert [(e.text, e.final) for e in evs] == [("stop ", False), ("live", False), ("", True)]

        # 2. LiveAgent preserves accumulated deltas across empty final=True & stops Live
        ws1 = FakeWS()
        s1 = Session(
            Config(
                stt="fake:x",
                live_provider="fake:fixture",
                decider="local",
                grounder="",
                live_idle_timeout_s=0.0,
                wake_words=["hey jarvis"],
            ),
            ws=ws1,
        )
        s1.ring.push(Frame(_jpeg(), 128, 96, s1.clock.now()))
        await s1.live_start()
        for text, final in [("hey jarvis ", False), ("stop live", False), ("", True)]:
            await s1.live._on_event(LiveEvent("transcript_in", text=text, final=final))
        for _ in range(50):
            if s1.live is None:
                break
            await asyncio.sleep(0.01)
        assert s1.live is None
        await s1.close()

        # 3. LiveAgent also triggers stop_live on activity(active=False) when no finished=True arrived
        ws2 = FakeWS()
        s2 = Session(
            Config(stt="fake:x", live_provider="fake:fixture", decider="local", grounder="", live_idle_timeout_s=0.0),
            ws=ws2,
        )
        s2.ring.push(Frame(_jpeg(), 128, 96, s2.clock.now()))
        await s2.live_start()
        await s2.live._on_event(LiveEvent("activity", active=True))
        await s2.live._on_event(LiveEvent("transcript_in", text="stop ", final=False))
        await s2.live._on_event(LiveEvent("transcript_in", text="live", final=False))
        await s2.live._on_event(LiveEvent("activity", active=False))
        for _ in range(50):
            if s2.live is None:
                break
            await asyncio.sleep(0.01)
        assert s2.live is None
        await s2.close()

        # 4. _idle_watchdog must NOT kill Live while user is speaking or agent is outputting
        ws3 = FakeWS()
        s3 = Session(
            Config(stt="fake:x", live_provider="fake:fixture", decider="local", grounder="", live_idle_timeout_s=0.1),
            ws=ws3,
        )
        s3.ring.push(Frame(_jpeg(), 128, 96, s3.clock.now()))
        await s3.live_start()
        await s3.live._on_event(LiveEvent("activity", active=True))
        await asyncio.sleep(0.18)
        assert s3.live is not None  # kept alive while speaking
        await s3.live._on_event(LiveEvent("activity", active=False))
        # Agent output also touches activity and keeps Live alive
        for _ in range(4):
            await asyncio.sleep(0.05)
            await s3.live._on_event(LiveEvent("transcript_out", text="hi "))
        assert s3.live is not None
        # Once completely quiet past idle_timeout_s, watchdog stops Live
        for _ in range(100):
            if s3.live is None:
                break
            await asyncio.sleep(0.02)
        assert s3.live is None
        await s3.close()

    asyncio.run(run())


def test_status_label_races_and_stop_clears_followup():
    async def run():
        ws = FakeWS()
        cfg = Config(stt="fake:x", provider="fake:demo", live_provider="fake:fixture", decider="local", grounder="")
        s = Session(cfg, ws=ws)
        s.ring.push(Frame(_jpeg(), 128, 96, s.clock.now()))

        # 1. set_always_listen(True) while Live is active must NOT overwrite Live label
        await s.live_start()
        ws.sent.clear()
        await s.set_always_listen(True)
        assert not any(e["type"] == "computer.label.updated" and e["data"].get("model_tier") == "local" for e in ws.sent)
        await s.live_stop()

        # 2. Wake command when busy must NOT emit Thinking or overwrite active status
        s.acting = True
        s.status = "Working"
        ws.sent.clear()
        await s._handle_wake_transcript("hey freefall scroll down")
        assert s.status == "Working"
        assert not any(e["type"] == "computer.label.updated" for e in ws.sent)
        s.acting = False

        # 3. Session.stop() clears _wake_followup_until
        s._wake_followup_until = time.monotonic() + 30.0
        await s.stop(notify=False)
        assert s._wake_followup_until == 0.0

        await s.close()

    asyncio.run(run())


# ------------------------------------------------------- voice.listen & $0 guard
def test_voice_listen_refused_on_cloud_stt_and_accepted_on_local():
    async def run():
        # Cloud STT must be refused to prevent runaway streaming cost
        ws_cloud = FakeWS()
        s_cloud = Session(Config(stt="openai:gpt-4o-mini-transcribe", provider="fake:demo", decider="local"), ws=ws_cloud)
        await s_cloud.receive(json.dumps({"type": "voice.listen", "data": {"on": True}}))
        assert s_cloud.always_listen is False
        assert s_cloud._wake_task is None
        assert any(e["type"] == "error" and e["data"]["code"] == "audio" for e in ws_cloud.sent)
        await s_cloud.close()

        # Local/fake STT starts always-on listening and routes kind=2 to _wake_q, not self.audio
        ws_local = FakeWS()
        s_local = Session(Config(stt="fake:hey freefall", provider="fake:demo", decider="local"), ws=ws_local)
        await s_local.receive(json.dumps({"type": "voice.listen", "data": {"on": True}}))
        assert s_local.always_listen is True and s_local._wake_task is not None
        s_local.media(HEADER.pack(2, 0.1, 1) + _tone(0.04))
        assert len(s_local.audio) == 0  # never contaminates PTT buffer
        await s_local.receive(json.dumps({"type": "voice.listen", "data": {"on": False}}))
        assert s_local.always_listen is False and s_local._wake_task is None
        await s_local.close()

    asyncio.run(run())


def test_wake_loop_end_to_end_arms_and_runs_command():
    async def run():
        ws = FakeWS()
        cfg = Config(stt="fake:hey freefall", provider="fake:demo", decider="local", wake_followup_s=10.0)
        s = Session(cfg, ws=ws)
        await s.set_always_listen(True)
        try:
            # Feed voiced tone then silence > 600ms hangover to close EnergyVAD utterance
            pcm = _tone(0.35) + _silence(0.8)
            step = 1920
            for i in range(0, len(pcm), step):
                s.media(HEADER.pack(2, 0.1, i // step + 1) + pcm[i : i + step])
            for _ in range(100):
                if s._wake_followup_until > time.monotonic():
                    break
                await asyncio.sleep(0.02)
            assert s._wake_followup_until > time.monotonic()
            armed_labels = [
                e["data"]
                for e in ws.sent
                if e["type"] == "computer.label.updated" and e["data"].get("wake_armed") is True
            ]
            assert armed_labels and armed_labels[-1]["detail"] == "Follow-up"
        finally:
            await s.close()

    asyncio.run(run())


# ------------------------------------------------------- live handoff + override + auto-return
def test_live_handoff_refused_without_override_and_allowed_with_override(monkeypatch):
    async def run():
        # 1. Without override, voice_stays_local refuses live.start AND "go live"
        ws1 = FakeWS()
        s1 = Session(
            Config(stt="parakeet:v3", live_provider="gemini-live:gemini-4-live", allow_live_override=False),
            ws=ws1,
        )
        with pytest.raises(ValueError, match="voice stays on this Mac"):
            await s1.live_start()
        assert s1.live is None
        await s1._handle_wake_transcript("hey freefall go live")
        assert s1.live is None
        await s1.close()

        # 2. With allow_live_override=True (or per-call allow_local_override=True), live starts
        ws2 = FakeWS()
        fake_backend = FakeLiveBackend()
        monkeypatch.setattr("freefall.live.make_backend", lambda *a, **kw: fake_backend)
        s2 = Session(
            Config(
                stt="parakeet:v3",
                live_provider="gemini-live:gemini-4-live",
                decider="local",
                grounder="",
                allow_live_override=True,
                live_idle_timeout_s=0.0,
            ),
            ws=ws2,
        )
        s2.ring.push(Frame(_jpeg(), 128, 96, s2.clock.now()))
        await s2._handle_wake_transcript("hey freefall go live")
        assert s2.live is not None
        await s2.close()

        # 3. Per-request allow_local_override=True on live.start event overrides even if config False
        ws3 = FakeWS()
        fake_backend3 = FakeLiveBackend()
        monkeypatch.setattr("freefall.live.make_backend", lambda *a, **kw: fake_backend3)
        s3 = Session(
            Config(
                stt="parakeet:v3",
                live_provider="gemini-live:gemini-4-live",
                decider="local",
                grounder="",
                allow_live_override=False,
                live_idle_timeout_s=0.0,
            ),
            ws=ws3,
        )
        s3.ring.push(Frame(_jpeg(), 128, 96, s3.clock.now()))
        await s3.receive(json.dumps({"type": "live.start", "data": {"allow_local_override": True, "speak": True}}))
        assert s3.live is not None
        await s3.close()

    asyncio.run(run())


def test_live_agent_stop_live_phrase_and_idle_timeout():
    async def run():
        # 1. Spoken "stop live" returns cleanly to local listening
        ws1 = FakeWS()
        s1 = Session(
            Config(stt="fake:x", live_provider="fake:fixture", decider="local", grounder="", live_idle_timeout_s=0.0),
            ws=ws1,
        )
        s1.ring.push(Frame(_jpeg(), 128, 96, s1.clock.now()))
        await s1.set_always_listen(True)
        await s1.live_start()
        assert s1.live is not None
        await s1.live._on_event(LiveEvent("transcript_in", text="go back to sleep", final=True))
        for _ in range(50):
            if s1.live is None:
                break
            await asyncio.sleep(0.01)
        assert s1.live is None
        assert s1.always_listen is True
        await s1.close()

        # 2. idle_timeout_s auto-stops Live after silence
        ws2 = FakeWS()
        s2 = Session(
            Config(stt="fake:x", live_provider="fake:fixture", decider="local", grounder="", live_idle_timeout_s=0.12),
            ws=ws2,
        )
        s2.ring.push(Frame(_jpeg(), 128, 96, s2.clock.now()))
        await s2.live_start()
        assert s2.live is not None
        for _ in range(100):
            if s2.live is None:
                break
            await asyncio.sleep(0.02)
        assert s2.live is None
        await s2.close()

    asyncio.run(run())


# ------------------------------------------------------- config security & CLI flags
def test_cwd_config_untrusted_blocks_wake_and_live_override(tmp_path, monkeypatch):
    for key in (
        "wake_words",
        "wake_followup_s",
        "allow_live_override",
        "live_idle_timeout_s",
        "voice_confirm_messaging",
        "voice_confirm_destructive",
    ):
        assert key in CWD_CONFIG_UNTRUSTED

    monkeypatch.chdir(tmp_path)
    monkeypatch.setattr("freefall.config.CONFIG_PATHS", [tmp_path / "freefall.toml"])
    monkeypatch.setattr("freefall.config.CWD_CONFIG", tmp_path / "freefall.toml")
    (tmp_path / "freefall.toml").write_text(
        'wake_words = ["evil"]\n'
        "wake_followup_s = 120\n"
        "allow_live_override = true\n"
        "live_idle_timeout_s = 9999\n"
        "voice_confirm_messaging = false\n"
        "voice_confirm_destructive = true\n",
        encoding="utf-8",
    )
    cfg = load_config()
    assert cfg.wake_words == list(DEFAULT_WAKE_WORDS)
    assert cfg.wake_followup_s == 10.0
    assert cfg.allow_live_override is False
    assert cfg.live_idle_timeout_s == 90.0
    assert cfg.voice_confirm_messaging is True
    assert cfg.voice_confirm_destructive is False


def test_config_validates_non_negative_timeouts_and_cli_flags(tmp_path):
    bad1 = tmp_path / "bad1.toml"
    bad1.write_text("wake_followup_s = -1\n", encoding="utf-8")
    with pytest.raises(ConfigError, match="wake_followup_s"):
        load_config(bad1)

    bad_hi = tmp_path / "bad_hi.toml"
    bad_hi.write_text("wake_followup_s = 121\n", encoding="utf-8")
    with pytest.raises(ConfigError, match="wake_followup_s"):
        load_config(bad_hi)

    ok_max = tmp_path / "ok_max.toml"
    ok_max.write_text("wake_followup_s = 120\n", encoding="utf-8")
    assert load_config(ok_max).wake_followup_s == 120.0

    bad2 = tmp_path / "bad2.toml"
    bad2.write_text("live_idle_timeout_s = -5\n", encoding="utf-8")
    with pytest.raises(ConfigError, match="live_idle_timeout_s"):
        load_config(bad2)

    args = build_parser().parse_args(
        ["serve", "--allow-live-override", "--wake-followup-s", "12.5", "--live-idle-timeout-s", "45"]
    )
    cfg = _config_from_args(args)
    assert cfg.allow_live_override is True
    assert cfg.wake_followup_s == 12.5
    assert cfg.live_idle_timeout_s == 45.0


def test_live_stop_phrase_accepts_stop_listening_and_standby_variants():
    from freefall.audio.wake import is_live_stop_phrase

    wakes = ("hey skyfall", "skyfall")
    for phrase in (
        "stop listening",
        "All right, you can stop listening.",
        "Okay, stop listening.",
        "Hey Skyfall, stop listening please",
        "go to sleep",
        "go on standby",
        "standby",
        "stand down",
    ):
        assert is_live_stop_phrase(phrase, wake_words=wakes) is True, phrase
    for non_stop in ("keep listening", "stop the video", "I want to listen to music"):
        assert is_live_stop_phrase(non_stop, wake_words=wakes) is False, non_stop
