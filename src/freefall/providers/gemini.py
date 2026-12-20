"""Google Gemini `streamGenerateContent` (SSE) over httpx."""

from __future__ import annotations

import contextlib
import re
import sys
from typing import AsyncIterator, Sequence

from ..redact import redact
from ._http import sse_json
from .base import Frame, Message, ProviderError, StreamTiming, ToolSpec


def default_thinking(model: str) -> dict | None:
    """Lowest-latency thinking setting for a control loop.

    Gemini 2.x Flash takes `thinkingBudget: 0`; Gemini 3.x Flash (except 3.8)
    uses `thinkingLevel: minimal`; Gemini 4 models and `gemini-3.8-flash`
    reject `minimal` and support `low` as their lowest level. Gemini 2/3 Pro
    models keep defaults.
    """
    if "helium" in model.lower():
        return {"thinkingLevel": "minimal"}
    m = re.search(r"gemini-(\d+)(?:\.(\d+))?", model)
    major = int(m.group(1)) if m else 2
    minor = int(m.group(2)) if m and m.group(2) is not None else 0
    if major >= 4:
        if any(tag in model for tag in ("live", "image", "tts", "embedding", "decision")):
            return None
        return {"thinkingLevel": "low"}
    if "flash" not in model:
        return None
    if major < 3:
        return {"thinkingBudget": 0}
    if major == 3 and minor >= 8:
        return {"thinkingLevel": "low"}
    return {"thinkingLevel": "minimal"}


_THINKING_UNSUPPORTED: set[tuple[str, str]] = set()
_THINKING_LEVEL_FALLBACK: dict[tuple[str, str], str] = {}
_MEDIA_RES_UNSUPPORTED: set[tuple[str, str, str]] = set()


def build_payload(
    messages: list[Message],
    images: Sequence[Frame],
    max_tokens: int,
    thinking: dict | None,
    media_resolution: str | None = None,
) -> dict:
    system = "\n\n".join(m.content for m in messages if m.role == "system")
    contents: list[dict] = []
    for m in messages:
        if m.role == "system":
            continue
        role = "model" if m.role == "assistant" else "user"
        contents.append({"role": role, "parts": [{"text": m.content}]})
    if images:
        if not contents or contents[-1]["role"] != "user":
            contents.append({"role": "user", "parts": []})
        parts = [{"inline_data": {"mime_type": f.mime, "data": f.b64()}} for f in images]
        contents[-1]["parts"] = parts + contents[-1]["parts"]
    gen: dict = {"maxOutputTokens": max_tokens, "temperature": 0.2}
    if thinking:
        gen["thinkingConfig"] = dict(thinking)
    if media_resolution:
        gen["mediaResolution"] = media_resolution
    payload: dict = {"contents": contents, "generationConfig": gen}
    if system:
        payload["systemInstruction"] = {"parts": [{"text": system}]}
    return payload


def _is_http_400(exc: ProviderError) -> bool:
    """Only the prefix comes from the HTTP status. The error body or an SSE
    error on a successful response can also mention 'HTTP 400'."""
    return str(exc).startswith("HTTP 400 from ")


def _drop_thinking_for_retry(payload: dict, exc: ProviderError) -> bool:
    """Retry a bad request once, reusing the frames encoded for this turn."""
    if not _is_http_400(exc):
        return False
    return payload["generationConfig"].pop("thinkingConfig", None) is not None


def _drop_media_resolution_for_retry(payload: dict, exc: ProviderError) -> bool:
    if not _is_http_400(exc):
        return False
    return payload["generationConfig"].pop("mediaResolution", None) is not None


class GeminiProvider:
    supports_images = True
    supports_audio_in = True  # via inline audio parts; the MVP streams text only
    # Gemini writes points on a 0-1000 grid whatever the prompt asks; the brain
    # converts them to the frame's pixels (commands.grid_to_frame).
    coordinate_space = "norm1000"

    def __init__(
        self,
        model: str,
        api_key: str | None,
        base_url: str,
        thinking: dict | None | str = "auto",
        media_resolution: str | None = None,
    ):
        self.model = model.removeprefix("models/")
        self.name = f"gemini:{self.model}"
        self._key = api_key
        self.base_url = base_url
        key = (self.base_url, self.model)
        self._thinking_auto = thinking == "auto"
        # Flash models think by default; for a control loop latency matters more.
        if self._thinking_auto:
            if key in _THINKING_UNSUPPORTED:
                self.thinking = None
            elif key in _THINKING_LEVEL_FALLBACK:
                self.thinking = {"thinkingLevel": _THINKING_LEVEL_FALLBACK[key]}
            else:
                self.thinking = default_thinking(self.model)
        else:
            self.thinking = thinking
        mr = (media_resolution or "").strip() or None
        mr_key = (self.base_url, self.model, mr) if mr else None
        self.media_resolution: str | None = None if (mr_key and mr_key in _MEDIA_RES_UNSUPPORTED) else mr
        self.timing = StreamTiming()

    async def stream(
        self,
        messages: list[Message],
        *,
        images: Sequence[Frame] = (),
        tools: Sequence[ToolSpec] = (),
        max_tokens: int = 800,
    ) -> AsyncIterator[str]:
        if not self._key:
            raise ProviderError("no Gemini API key (set GEMINI_API_KEY)")
        url = f"{self.base_url}/models/{self.model}:streamGenerateContent?alt=sse"
        headers = {"x-goog-api-key": self._key, "content-type": "application/json"}
        self.timing = StreamTiming()
        key = (self.base_url, self.model)
        if self._thinking_auto:
            if key in _THINKING_UNSUPPORTED:
                thinking = None
            elif key in _THINKING_LEVEL_FALLBACK:
                thinking = {"thinkingLevel": _THINKING_LEVEL_FALLBACK[key]}
            else:
                thinking = self.thinking
        else:
            thinking = self.thinking
        orig_mr = self.media_resolution
        mr_key = (self.base_url, self.model, orig_mr) if orig_mr else None
        media_resolution = None if (mr_key and mr_key in _MEDIA_RES_UNSUPPORTED) else orig_mr
        payload = build_payload(messages, images, max_tokens, thinking, media_resolution=media_resolution)
        saved_thinking = (
            dict(payload["generationConfig"]["thinkingConfig"])
            if "thinkingConfig" in payload["generationConfig"]
            else None
        )
        dropped_thinking = False
        downgraded_thinking = False
        dropped_media_res = False
        thinking_blamed = False
        tried_restored_thinking = False
        while True:
            retried = dropped_thinking or downgraded_thinking or dropped_media_res
            yielded = False
            try:
                async with contextlib.aclosing(
                    sse_json(url, headers=headers, payload=payload, timing=self.timing, base_url=self.base_url)
                ) as events:
                    async for ev in events:
                        if "error" in ev:
                            err = ev["error"] if isinstance(ev["error"], dict) else {}
                            status = err.get("status", "unknown")
                            detail = redact(str(err.get("message") or ""))[:200]
                            raise ProviderError(f"Gemini error: {status}" + (f": {detail}" if detail else ""))
                        for cand in ev.get("candidates", []):
                            for part in cand.get("content", {}).get("parts", []):
                                text = part.get("text")
                                if text and not part.get("thought"):
                                    self.timing.mark_token()
                                    # Any output rules out retrying the first request.
                                    # Only a nonblank reply confirms the fallback.
                                    if not yielded:
                                        yielded = not retried or not text.isspace()
                                    yield text
                        usage = ev.get("usageMetadata")
                        if usage:
                            self.timing.input_tokens = usage.get("promptTokenCount")
                            self.timing.output_tokens = usage.get("candidatesTokenCount")
            except ProviderError as exc:
                if not yielded and _is_http_400(exc):
                    gen = payload["generationConfig"]
                    low = str(exc).lower()
                    mentions_mr = "mediaresolution" in low or "media_resolution" in low
                    mentions_thinking = "thinking" in low
                    if mentions_mr and "mediaResolution" in gen:
                        gen.pop("mediaResolution", None)
                        dropped_media_res = True
                        if (
                            dropped_thinking
                            and not thinking_blamed
                            and not tried_restored_thinking
                            and saved_thinking is not None
                        ):
                            gen["thinkingConfig"] = dict(saved_thinking)
                            dropped_thinking = False
                            tried_restored_thinking = True
                        self.timing = StreamTiming()
                        continue
                    if mentions_thinking and "thinkingConfig" in gen:
                        cur_tc = gen["thinkingConfig"]
                        if (
                            isinstance(cur_tc, dict)
                            and cur_tc.get("thinkingLevel") == "minimal"
                            and not downgraded_thinking
                        ):
                            gen["thinkingConfig"] = {"thinkingLevel": "low"}
                            downgraded_thinking = True
                            thinking_blamed = True
                            print(
                                f"freefall: gemini {self.model} rejected thinkingLevel=minimal (HTTP 400); "
                                "retrying with low",
                                file=sys.stderr,
                            )
                            self.timing = StreamTiming()
                            continue
                        prev_tc = gen.pop("thinkingConfig", None)
                        dropped_thinking = True
                        thinking_blamed = True
                        print(
                            f"freefall: gemini {self.model} rejected thinkingConfig={prev_tc!r} (HTTP 400); "
                            "retrying without thinkingConfig",
                            file=sys.stderr,
                        )
                        self.timing = StreamTiming()
                        continue
                    if "thinkingConfig" in gen:
                        prev_tc = gen.pop("thinkingConfig", None)
                        dropped_thinking = True
                        print(
                            f"freefall: gemini {self.model} HTTP 400; retrying without thinkingConfig={prev_tc!r}",
                            file=sys.stderr,
                        )
                        self.timing = StreamTiming()
                        continue
                    if "mediaResolution" in gen:
                        gen.pop("mediaResolution", None)
                        dropped_media_res = True
                        if (
                            dropped_thinking
                            and not thinking_blamed
                            and not tried_restored_thinking
                            and saved_thinking is not None
                        ):
                            gen["thinkingConfig"] = dict(saved_thinking)
                            dropped_thinking = False
                            tried_restored_thinking = True
                        self.timing = StreamTiming()
                        continue
                raise
            if yielded:
                if dropped_thinking:
                    self.thinking = None
                    if self._thinking_auto:
                        _THINKING_UNSUPPORTED.add(key)
                        _THINKING_LEVEL_FALLBACK.pop(key, None)
                elif downgraded_thinking:
                    self.thinking = {"thinkingLevel": "low"}
                    if self._thinking_auto:
                        _THINKING_LEVEL_FALLBACK[key] = "low"
                if dropped_media_res and mr_key is not None:
                    self.media_resolution = None
                    _MEDIA_RES_UNSUPPORTED.add(mr_key)
            self.timing.mark_done()
            return


def create(model: str, config) -> GeminiProvider:
    return GeminiProvider(
        model,
        config.api_key("gemini"),
        config.base_url("gemini"),
        media_resolution=getattr(config, "gemini_media_resolution", "") or None,
    )
