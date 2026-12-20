"""Phase 3 latency tests: frame base64 caching, HTTP pooling/warming, Gemini
mediaResolution & STT resampling, Anthropic prompt caching, fast JPEG validation,
bounded fresh(), non-vision decider guards, and adaptive _settle()."""

from __future__ import annotations

import asyncio
import base64
import inspect
import io
import json
import time
import wave
from io import BytesIO
from unittest.mock import patch

import httpx
import pytest
from PIL import Image

from freefall.audio import stt as stt_mod
from freefall.brain import loop as loop_mod
from freefall.brain.prompt import DRAW_IN_APP, DRAW_SECTION, system_prompt, task_mentions_drawing
from freefall.capture import encode_jpeg
from freefall.config import Config
from freefall.decide.local import LocalDecider
from freefall.decide.nemotron import NemotronDecider
from freefall.elements import ElementStore, parse_table
from freefall.providers import _http, anthropic as anthropic_mod, gemini as gemini_mod, openai_responses
from freefall.providers.base import Message, ProviderError
from freefall.server.session import HEADER, Session
from freefall.types import Frame
from test_brain import _live, make


def _sse(events):
    body = "".join(f"data: {json.dumps(e)}\n\n" for e in events) + "data: [DONE]\n\n"
    return httpx.Response(200, content=body.encode(), headers={"content-type": "text/event-stream"})


def _jpeg_bytes(w=128, h=96, color="white") -> bytes:
    buf = BytesIO()
    Image.new("RGB", (w, h), color).save(buf, "JPEG")
    return buf.getvalue()


# ------------------------------------------------------------ Frame.b64 cache
def test_frame_b64_caches_and_excludes_cache_from_equality_and_repr(monkeypatch):
    calls = 0
    real = base64.b64encode

    def counting(b):
        nonlocal calls
        calls += 1
        return real(b)

    monkeypatch.setattr(base64, "b64encode", counting)
    f1 = Frame(b"hello-jpeg", 10, 10, 0.0)
    f2 = Frame(b"hello-jpeg", 10, 10, 0.0)
    assert f1.b64() == "aGVsbG8tanBlZw=="
    assert f1.b64() == "aGVsbG8tanBlZw=="
    assert f1.data_url() == "data:image/jpeg;base64,aGVsbG8tanBlZw=="
    assert calls == 1
    assert f1 == f2
    assert "_b64" not in repr(f1)


# -------------------------------------------------------- _http limits & warm
def test_http_default_limits_and_warm_http(monkeypatch):
    assert _http.DEFAULT_LIMITS.max_keepalive_connections == 20
    assert _http.DEFAULT_LIMITS.max_connections == 40
    assert _http.DEFAULT_LIMITS.keepalive_expiry == 120.0

    seen = []

    def handler(req: httpx.Request) -> httpx.Response:
        seen.append((req.method, str(req.url)))
        return httpx.Response(200)

    c = httpx.AsyncClient(transport=httpx.MockTransport(handler))
    monkeypatch.setattr(_http, "client", lambda base_url="": c)

    async def go():
        await _http.warm_http("")
        await _http.warm_http("http://127.0.0.1:8000/v1")
        await _http.warm_http("http://localhost:11434/v1")
        await _http.warm_http("http://[::1]:8000/v1")
        assert seen == []
        await _http.warm_http("https://api.example.com/v1beta")
        await c.aclose()

    asyncio.run(go())
    assert seen == [("HEAD", "https://api.example.com/")]


def test_warm_http_swallows_errors_silently(monkeypatch):
    def boom(req: httpx.Request) -> httpx.Response:
        raise httpx.ConnectError("offline")

    c = httpx.AsyncClient(transport=httpx.MockTransport(boom))
    monkeypatch.setattr(_http, "client", lambda base_url="": c)

    async def go():
        await _http.warm_http("https://api.example.com/v1")
        await c.aclose()

    asyncio.run(go())


# -------------------------------------------- OpenAIResponses pooled client
def test_openai_responses_uses_frame_b64_and_pooled_client(monkeypatch):
    frame = Frame(b"abc", 4, 4, 0.0)
    b64_calls = 0
    real_b64 = Frame.b64

    def spy_b64(self):
        nonlocal b64_calls
        b64_calls += 1
        return real_b64(self)

    monkeypatch.setattr(Frame, "b64", spy_b64)
    part = openai_responses.image_part(frame)
    assert part == {"type": "input_image", "image_url": "data:image/jpeg;base64,YWJj"}
    assert b64_calls == 1

    pooled_urls = []

    def handler(req: httpx.Request) -> httpx.Response:
        body = (
            'data: {"type":"response.output_text.delta","delta":"ok"}\n\n'
            'data: {"type":"response.completed","response":{"usage":{"input_tokens":5,"output_tokens":2}}}\n\n'
        )
        return httpx.Response(200, content=body.encode())

    c = httpx.AsyncClient(transport=httpx.MockTransport(handler))
    monkeypatch.setattr(_http, "client", lambda url="": pooled_urls.append(url) or c)

    async def go():
        p = openai_responses.OpenAIResponses(api_key="k", base_url="https://api.openai.com/v1")
        chunks = [x async for x in p.stream([Message("user", "hi")], images=[frame])]
        assert chunks == ["ok"]
        assert not c.is_closed  # pooled client is reused, never closed per request
        await c.aclose()

    asyncio.run(go())
    assert pooled_urls == ["https://api.openai.com/v1"]


# ------------------------------------ Gemini mediaResolution & module caches
def test_gemini_media_resolution_and_400_fallback_caches(monkeypatch):
    monkeypatch.setattr(gemini_mod, "_THINKING_UNSUPPORTED", set())
    monkeypatch.setattr(gemini_mod, "_MEDIA_RES_UNSUPPORTED", set())

    frame = Frame(b"jpg", 8, 8, 0.0)
    msgs = [Message("system", "sys"), Message("user", "go")]
    p_payload = gemini_mod.build_payload(msgs, [frame], 100, {"thinkingLevel": "low"}, "MEDIA_RESOLUTION_MEDIUM")
    assert p_payload["generationConfig"]["mediaResolution"] == "MEDIA_RESOLUTION_MEDIUM"
    assert "inline_data" in p_payload["contents"][-1]["parts"][0]

    seen_gens = []

    def handler(req: httpx.Request) -> httpx.Response:
        gen = json.loads(req.content)["generationConfig"]
        seen_gens.append(dict(gen))
        if "thinkingConfig" in gen:
            return httpx.Response(400, json={"error": {"message": "no thinking"}})
        if "mediaResolution" in gen:
            return httpx.Response(400, json={"error": {"message": "no mediaResolution"}})
        return _sse([{"candidates": [{"content": {"parts": [{"text": "done \"ok\"\n"}]}}]}])

    c = httpx.AsyncClient(transport=httpx.MockTransport(handler))
    monkeypatch.setattr(_http, "client", lambda base_url="": c)
    monkeypatch.setenv("GEMINI_API_KEY", "g")
    cfg = Config(gemini_media_resolution="MEDIA_RESOLUTION_MEDIUM")

    async def go():
        p1 = gemini_mod.create("gemini-4-test", cfg)
        out1 = [x async for x in p1.stream(msgs, images=[frame])]
        assert out1 == ['done "ok"\n']
        # A brand-new provider instance remembers both unsupported flags and sends neither.
        p2 = gemini_mod.create("gemini-4-test", cfg)
        out2 = [x async for x in p2.stream(msgs, images=[frame])]
        assert out2 == ['done "ok"\n']
        await c.aclose()

    asyncio.run(go())
    assert len(seen_gens) == 4
    assert "thinkingConfig" in seen_gens[0] and "mediaResolution" in seen_gens[0]
    assert "thinkingConfig" not in seen_gens[1] and "mediaResolution" in seen_gens[1]
    assert "thinkingConfig" not in seen_gens[2] and "mediaResolution" not in seen_gens[2]
    assert "thinkingConfig" not in seen_gens[3] and "mediaResolution" not in seen_gens[3]


def test_gemini_400_media_resolution_does_not_poison_thinking_and_respects_overrides(monkeypatch):
    monkeypatch.setattr(gemini_mod, "_THINKING_UNSUPPORTED", set())
    monkeypatch.setattr(gemini_mod, "_MEDIA_RES_UNSUPPORTED", set())

    frame = Frame(b"jpg", 8, 8, 0.0)
    msgs = [Message("user", "go")]

    # Case 1: 400 explicitly mentions mediaResolution -> drops mediaResolution FIRST,
    # preserves thinkingConfig, does NOT poison _THINKING_UNSUPPORTED, and keys
    # _MEDIA_RES_UNSUPPORTED by (base_url, model, media_resolution).
    seen1 = []

    def handler_named(req: httpx.Request) -> httpx.Response:
        gen = json.loads(req.content)["generationConfig"]
        seen1.append(dict(gen))
        if gen.get("mediaResolution") == "MEDIA_RESOLUTION_ULTRA_HIGH":
            return httpx.Response(400, json={"error": {"message": "Unknown name mediaResolution value"}})
        return _sse([{"candidates": [{"content": {"parts": [{"text": "wait 1\n"}]}}]}])

    c1 = httpx.AsyncClient(transport=httpx.MockTransport(handler_named))
    monkeypatch.setattr(_http, "client", lambda base_url="": c1)
    monkeypatch.setenv("GEMINI_API_KEY", "g")

    async def go1():
        p1 = gemini_mod.create("gemini-4-alpha", Config(gemini_media_resolution="MEDIA_RESOLUTION_ULTRA_HIGH"))
        assert [x async for x in p1.stream(msgs, images=[frame])] == ["wait 1\n"]
        # Different resolution on the SAME model is NOT blocked by the 3-tuple cache.
        p2 = gemini_mod.create("gemini-4-alpha", Config(gemini_media_resolution="MEDIA_RESOLUTION_MEDIUM"))
        assert [x async for x in p2.stream(msgs, images=[frame])] == ["wait 1\n"]
        await c1.aclose()

    asyncio.run(go1())
    assert len(seen1) == 3
    assert "thinkingConfig" in seen1[0] and seen1[0]["mediaResolution"] == "MEDIA_RESOLUTION_ULTRA_HIGH"
    assert "thinkingConfig" in seen1[1] and "mediaResolution" not in seen1[1]
    assert "thinkingConfig" in seen1[2] and seen1[2]["mediaResolution"] == "MEDIA_RESOLUTION_MEDIUM"
    assert gemini_mod._THINKING_UNSUPPORTED == set()
    assert len(gemini_mod._MEDIA_RES_UNSUPPORTED) == 1
    assert next(iter(gemini_mod._MEDIA_RES_UNSUPPORTED))[2] == "MEDIA_RESOLUTION_ULTRA_HIGH"

    # Case 2: Generic 400 (mentions neither) when only mediaResolution fails ->
    # drops thinking first, retry still 400 -> RESTORES thinkingConfig & drops mediaResolution!
    seen2 = []

    def handler_generic(req: httpx.Request) -> httpx.Response:
        gen = json.loads(req.content)["generationConfig"]
        seen2.append(dict(gen))
        if "mediaResolution" in gen:
            return httpx.Response(400, json={"error": {"message": "Invalid argument"}})
        return _sse([{"candidates": [{"content": {"parts": [{"text": "wait 1\n"}]}}]}])

    c2 = httpx.AsyncClient(transport=httpx.MockTransport(handler_generic))
    monkeypatch.setattr(_http, "client", lambda base_url="": c2)

    async def go2():
        p = gemini_mod.create("gemini-4-beta", Config(gemini_media_resolution="MEDIA_RESOLUTION_HIGH"))
        assert [x async for x in p.stream(msgs, images=[frame])] == ["wait 1\n"]
        await c2.aclose()

    asyncio.run(go2())
    assert len(seen2) == 3
    assert "thinkingConfig" in seen2[0] and "mediaResolution" in seen2[0]
    assert "thinkingConfig" not in seen2[1] and "mediaResolution" in seen2[1]
    assert "thinkingConfig" in seen2[2] and "mediaResolution" not in seen2[2]
    assert gemini_mod._THINKING_UNSUPPORTED == set()

    # Case 3: Explicit non-"auto" thinking override is respected even if model is in _THINKING_UNSUPPORTED.
    base_url = Config().base_url("gemini")
    gemini_mod._THINKING_UNSUPPORTED.add((base_url, "gemini-4-gamma"))
    seen3 = []

    def handler_override(req: httpx.Request) -> httpx.Response:
        seen3.append(json.loads(req.content)["generationConfig"])
        return _sse([{"candidates": [{"content": {"parts": [{"text": "wait 1\n"}]}}]}])

    c3 = httpx.AsyncClient(transport=httpx.MockTransport(handler_override))
    monkeypatch.setattr(_http, "client", lambda base_url="": c3)

    async def go3():
        p = gemini_mod.GeminiProvider("gemini-4-gamma", "g", base_url, thinking={"thinkingBudget": 64})
        assert [x async for x in p.stream(msgs, images=[frame])] == ["wait 1\n"]
        await c3.aclose()

    asyncio.run(go3())
    assert seen3[0]["thinkingConfig"] == {"thinkingBudget": 64}


# ----------------------------------------- Anthropic ephemeral prompt caching
def test_anthropic_prompt_cache_threshold():
    short = "s" * (anthropic_mod.PROMPT_CACHE_MIN_CHARS - 1)
    long = "s" * anthropic_mod.PROMPT_CACHE_MIN_CHARS
    p_short = anthropic_mod.build_payload("m", [Message("system", short), Message("user", "u")], (), 100)
    p_long = anthropic_mod.build_payload("m", [Message("system", long), Message("user", "u")], (), 100)
    assert p_short["system"] == short
    assert p_long["system"] == [{"type": "text", "text": long, "cache_control": {"type": "ephemeral"}}]


# ------------------------------ GeminiTranscription resample + thinking retry
def test_gemini_stt_resamples_and_retries_without_thinking(monkeypatch):
    monkeypatch.setattr(stt_mod, "_GEMINI_STT_THINKING_UNSUPPORTED", set())
    seen_bodies = []

    def handler(req: httpx.Request) -> httpx.Response:
        body = json.loads(req.content)
        seen_bodies.append(body)
        if "thinkingConfig" in body["generationConfig"]:
            return httpx.Response(400, json={"error": {"message": "bad thinking"}})
        return httpx.Response(200, json={"candidates": [{"content": {"parts": [{"text": "hello world"}]}}]})

    c = httpx.AsyncClient(transport=httpx.MockTransport(handler))
    monkeypatch.setattr(stt_mod, "client", lambda base_url="": c)
    pcm_24k = b"\x00\x10\x00\xf0" * 1200  # 0.1s at 24 kHz

    async def go():
        rec = stt_mod.GeminiTranscription("gemini-3.5-flash-lite", "k", "https://generativelanguage.googleapis.com/v1beta")
        # Odd-length PCM is defensively truncated instead of crashing resample().
        text1 = await rec.transcribe(pcm_24k + b"\x7f", 24000)
        # Second call uses cached thinking-unsupported state (single request, no 400 retry).
        text2 = await rec.transcribe(pcm_24k, 24000)
        await c.aclose()
        return text1, text2

    assert asyncio.run(go()) == ("hello world", "hello world")
    assert len(seen_bodies) == 3
    assert seen_bodies[0]["generationConfig"]["thinkingConfig"] == {"thinkingLevel": "minimal"}
    assert seen_bodies[0]["generationConfig"]["maxOutputTokens"] == 1024
    assert "thinkingConfig" not in seen_bodies[1]["generationConfig"]
    assert seen_bodies[1]["generationConfig"]["maxOutputTokens"] == 256
    assert "thinkingConfig" not in seen_bodies[2]["generationConfig"]
    wav_bytes = base64.b64decode(seen_bodies[0]["contents"][0]["parts"][0]["inline_data"]["data"])
    with wave.open(io.BytesIO(wav_bytes), "rb") as wf:
        assert wf.getframerate() == stt_mod.LOCAL_RATE == 16000


# ----------------------------- Session: prewarm_http, media EOI, fresh() cap
def test_session_prewarm_http_gated_throttled_and_cancelled(monkeypatch):
    warmed = []

    async def fake_warm(url: str, timeout: float = 3.0) -> None:
        warmed.append(url)
        await asyncio.sleep(0.05)

    monkeypatch.setattr("freefall.server.session.warm_http", fake_warm)
    monkeypatch.setenv("GEMINI_API_KEY", "g")
    monkeypatch.setenv("OPENAI_API_KEY", "o")

    async def go():
        # Default prewarm_http=False does nothing.
        s_off = Session(Config(provider="gemini:gemini-3.5-flash", prewarm_http=False))
        await s_off.create({"modes": ["dry-run"], "mode": "dry-run"})
        await asyncio.sleep(0.01)
        assert s_off.warming is None and s_off._http_warm_task is None and warmed == []
        await s_off.close()

        # prewarm_http=True warms on create, throttles within 60s, leaves Session.warming None.
        s_on = Session(
            Config(
                provider="gemini:gemini-3.5-flash",
                escalation_provider="openai:gpt-6-luna",
                stt="parakeet:v3",
                prewarm_http=True,
            )
        )
        await s_on.create({"modes": ["dry-run"], "mode": "dry-run"})
        assert s_on.warming is None and s_on._http_warm_task is not None
        await s_on._http_warm_task
        first_count = len(warmed)
        assert first_count == 2  # gemini + openai
        # First PTT chunk within 60s is throttled.
        s_on.media(HEADER.pack(2, 0.0, 1) + b"\x00\x10" * 100)
        await asyncio.sleep(0.01)
        assert len(warmed) == first_count
        # Past 60s throttle: first PTT chunk on fresh buffer triggers warm again.
        s_on.audio.clear()
        s_on._last_http_warm_t -= 61.0
        s_on.media(HEADER.pack(2, 0.1, 2) + b"\x00\x10" * 100)
        assert s_on._http_warm_task is not None
        # Close cancels in-flight HTTP warm task cleanly.
        await s_on.close()
        assert s_on._http_warm_task.done()

    asyncio.run(go())


def test_session_prewarm_http_checks_base_url_and_skips_missing_keys(monkeypatch):
    warmed = []

    async def fake_warm(url: str, timeout: float = 3.0) -> None:
        warmed.append(url)

    monkeypatch.setattr("freefall.server.session.warm_http", fake_warm)
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    monkeypatch.delenv("GOOGLE_API_KEY", raising=False)
    monkeypatch.setenv("OPENAI_API_KEY", "o")
    monkeypatch.delenv("FREEFALL_ALLOW_CLEARTEXT_BASE_URL", raising=False)

    async def go():
        cfg = Config(
            provider="gemini:gemini-3.5-flash",  # missing key -> skipped
            escalation_provider="openai:gpt-6-luna",  # bad cleartext remote URL -> rejected by check_base_url
            stt="parakeet:v3",
            prewarm_http=True,
        )
        cfg.base_urls["openai"] = "http://evil.example.com/v1"
        s = Session(cfg)
        await s.create({"modes": ["dry-run"], "mode": "dry-run"})
        assert s._http_warm_task is None
        assert warmed == []
        await s.close()

    asyncio.run(go())


def test_session_media_uses_draft_decode_and_rejects_corrupt_or_truncated_jpeg():
    from PIL.JpegImagePlugin import JpegImageFile

    s = Session(Config(log_sessions=False))
    try:
        jpeg = encode_jpeg(Image.new("RGB", (64, 48), "blue"))
        draft_calls = []
        orig_draft = JpegImageFile.draft

        def spy_draft(self, mode, size):
            draft_calls.append((mode, size))
            return orig_draft(self, mode, size)

        with patch.object(JpegImageFile, "draft", spy_draft):
            s.media(HEADER.pack(1, 0.25, 1) + jpeg)
        assert draft_calls == [("L", (64, 64))]
        assert s.ring.newest() is not None and (s.ring.newest().width, s.ring.newest().height) == (64, 48)
        with pytest.raises(OSError, match="truncated"):
            s.media(HEADER.pack(1, 0.5, 2) + jpeg[:-2])
        # Corrupt scan body WITH valid SOF header and valid EOI trailer is rejected at ingress.
        sos = jpeg.index(b"\xff\xda")
        corrupt_with_eoi = jpeg[: sos + 4] + b"\xff\xd9"
        with pytest.raises(OSError):
            s.media(HEADER.pack(1, 0.75, 3) + corrupt_with_eoi)
    finally:
        s.tasks.close()


def test_session_fresh_caps_wait_at_0_5s_for_recent_frame_and_enforces_stale_frame():
    async def go():
        s = Session(Config(log_sessions=False))
        try:
            # Recent frame (< 2.5s old): waits ~0.5s then falls back to ring.newest().
            s.ring.push(Frame(_jpeg_bytes(), 128, 96, s.clock.now()))
            s.fresh_after = s.clock.now() + 1.0
            t0 = time.monotonic()
            await s.fresh()
            elapsed = time.monotonic() - t0
            assert 0.45 <= elapsed < 1.2
            assert s.fresh_after is None

            # Stale frame (>= 2.5s old): does NOT fall back after 0.5s; keeps waiting for a fresh frame.
            s.ring.push(Frame(_jpeg_bytes(), 128, 96, s.clock.now() - 5.0))
            s.fresh_after = s.clock.now()

            async def deliver_fresh():
                await asyncio.sleep(0.65)
                s.ring.push(Frame(_jpeg_bytes(), 128, 96, s.clock.now() + 0.1))

            asyncio.create_task(deliver_fresh())
            t0 = time.monotonic()
            await s.fresh()
            elapsed = time.monotonic() - t0
            assert elapsed >= 0.6
            assert s.fresh_after is None
        finally:
            await s.close()

    asyncio.run(go())


# ----------------------------- Brain latency: wait_for, vision guard, settle
def test_element_store_wait_for_default_timeout_is_0_12():
    sig = inspect.signature(ElementStore.wait_for)
    assert sig.parameters["timeout"].default == pytest.approx(0.12)


def test_non_vision_deciders_skip_replan_and_early_done():
    for decider in (None, LocalDecider(), NemotronDecider()):
        brain, _, _, _ = make(['click 10 10\n', 'done "ok"\n'], dry_run=False, app_response_timeout_s=0.01)
        brain.decider = decider
        assert not brain._has_vision_decider()

    replan_called = []
    early_called = []
    brain, _, _, _ = make(
        ['type "hi"\n', 'done "ok"\n'],
        decider=LocalDecider(),
        dry_run=False,
        app_response_timeout_s=0.01,
        replan_check=True,
        early_done_threshold=0.8,
    )

    async def spy_replan(*a, **k):
        replan_called.append(True)

    async def spy_early(*a, **k):
        early_called.append(True)
        return 0.99

    brain._replan_watch = spy_replan
    brain._early_done = spy_early
    result = asyncio.run(brain.run("type hi"))
    assert result.status == "done"
    assert replan_called == [] and early_called == []


def test_double_build_context_skipped_when_telemetry_unused(monkeypatch):
    calls = 0
    real_build = loop_mod.build_context

    def counting_build(**kw):
        nonlocal calls
        calls += 1
        return real_build(**kw)

    monkeypatch.setattr(loop_mod, "build_context", counting_build)
    brain, _, _, _ = make(['done "ok"\n'])
    assert brain.telemetry is None
    brain.hints.append("secret memory")
    brain.private_hints.append("secret memory")
    assert asyncio.run(brain.run("test")).status == "done"
    assert calls == 1


def test_settle_skips_on_done_with_local_decider_and_caps_non_nav_verbs():
    # 1. `type` + `done` with LocalDecider does NOT call _settle() at all.
    settle_calls = []
    brain, _, _, _ = make(
        ['type "hello"\ndone "typed"\n'],
        decider=LocalDecider(),
        dry_run=False,
        app_response_timeout_s=1.5,
    )
    orig_settle = brain._settle

    async def spy_settle():
        settle_calls.append(True)
        return await orig_settle()

    brain._settle = spy_settle
    t0 = time.monotonic()
    res = asyncio.run(brain.run("type hello"))
    assert res.status == "done" and settle_calls == []
    assert time.monotonic() - t0 < 0.3

    # 2. Non-navigation verb (`scroll`) caps settle wait at <= 0.4s even with app_response_timeout_s=1.5.
    brain2, _, _, _ = make(
        ["scroll 100 100 0 200\n", 'done "scrolled"\n'],
        decider=LocalDecider(),
        dry_run=False,
        app_response_timeout_s=1.5,
    )
    t0 = time.monotonic()
    res2 = asyncio.run(brain2.run("scroll down"))
    elapsed = time.monotonic() - t0
    assert res2.status == "done"
    assert elapsed < 0.8
    assert brain2._last_dispatch_t is None and brain2._last_posted_client_t is None


def test_settle_races_elements_next_table_and_frontmost_app():
    async def go():
        store = ElementStore()
        t1 = parse_table(dict(table="t1", frame_seq=1, frame=[1280, 831], elements=[]))
        store.put(t1)
        brain, _, _, _ = make(
            ["click 10 10\n", 'done "ok"\n'],
            decider=LocalDecider(),
            dry_run=False,
            app_response_timeout_s=2.0,
        )
        brain.elements = store
        brain._table_at_mutation = t1
        brain._seq_at_mutation = brain.ring.seq
        brain._last_dispatch_t = brain.clock.now()
        brain._last_mutating_cmd = loop_mod.parse_line("click 10 10", width=1280, height=831)

        async def push_table_and_frame():
            # First push a stale table (frame_seq <= seq_at_mutation) -> must NOT settle!
            await asyncio.sleep(0.03)
            store.put(parse_table(dict(table="t_stale", frame_seq=brain._seq_at_mutation, frame=[1280, 831], elements=[])))
            # Then push fresh table + matching frame in ring.
            await asyncio.sleep(0.05)
            f2 = brain.ring.push(Frame(_jpeg_bytes(1280, 831), 1280, 831, brain.clock.now(), changed=False))
            store.put(parse_table(dict(table="t2", frame_seq=f2.seq, frame=[1280, 831], elements=[])))

        asyncio.create_task(push_table_and_frame())
        t0 = time.monotonic()
        no_change = await brain._settle()
        assert no_change is False
        assert time.monotonic() - t0 >= 0.07
        assert time.monotonic() - t0 < 0.6
        assert brain._last_dispatch_t is None and brain._last_posted_client_t is None

        # Now test frontmost_app race (waits briefly <= 0.15s for post-dispatch frame).
        front = ["Safari"]
        brain.elements = None
        brain.frontmost_app = lambda: front[0]
        brain._front_at_mutation = "Safari"
        brain._last_dispatch_t = brain.clock.now()
        brain._last_mutating_cmd = loop_mod.parse_line("click 10 10", width=1280, height=831)

        async def switch_app():
            await asyncio.sleep(0.05)
            front[0] = "Notes"

        asyncio.create_task(switch_app())
        t0 = time.monotonic()
        no_change = await brain._settle()
        assert no_change is False
        elapsed = time.monotonic() - t0
        assert 0.15 <= elapsed < 0.6

    asyncio.run(go())


def test_prompt_draw_in_app_toggle_and_chaining_rule():
    for drawing_task in (
        "draw a circle on the canvas",
        "sketch a house",
        "it was drawn by hand",
        "sketching a wireframe",
        "painting the background",
        "doodling a cat",
        "tracing the outline",
        "dibuja un cuadrado",
        "dessiner une maison",
        "zeichne einen Kreis",
        "画一个圆",
        "猫を描く",
        "집을 그려줘",
    ):
        assert task_mentions_drawing(drawing_task), drawing_task
    assert not task_mentions_drawing("search for flights to Tokyo")

    default_p = system_prompt()
    assert DRAW_IN_APP in default_p and DRAW_SECTION in default_p
    assert "Chain deterministic steps in the same turn" in default_p

    trimmed = system_prompt(include_draw_in_app=False)
    assert "You can draw." not in trimmed
    assert "Never draw a signature or initials" in trimmed
    assert "Marking up the user's screen (an overlay: shown, never clicked; nothing in the app changes):" in trimmed
    assert "to draw in the app itself" not in trimmed
