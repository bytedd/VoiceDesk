"""VoiceDesk local Apple Silicon MLX Fast Brain + Streaming Neural TTS server.

Serves strictly on loopback (default 127.0.0.1:11435):
  - GET  /health
  - POST /v1/chat/completions     (OpenAI-compatible SSE streaming with static system-prompt KV-cache reuse)
  - POST /v1/audio/speech         (WAV fallback endpoint)
  - POST /v1/audio/speech/stream  (Low-latency streaming 24kHz s16le mono PCM chunks with instant barge-in cancel)

All Metal/MLX GPU work is serialized on a single dedicated executor thread so
concurrent chat + TTS requests never collide on the Metal command buffer.
"""

from __future__ import annotations

import argparse
import asyncio
import base64
from concurrent.futures import ThreadPoolExecutor
import copy
import io
import json
import os
from pathlib import Path
import queue
import threading
import time
from typing import Any, Iterator
import uuid

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse, Response, StreamingResponse
import numpy as np
from pydantic import BaseModel, Field
import soundfile as sf
import uvicorn

from download_models import (
    DEFAULT_LLM_DIRNAME,
    DEFAULT_TTS_DIRNAME,
    models_root,
)


def _safe_log(msg: str) -> None:
    """Writes a status line without ever crashing inference when a parent stdout pipe closes (BrokenPipeError)."""
    try:
        print(msg, flush=True)
    except OSError:
        pass


class ChatMessage(BaseModel):
    role: str
    content: Any


class ChatCompletionRequest(BaseModel):
    model: str | None = None
    messages: list[ChatMessage]
    temperature: float = 0.2
    max_tokens: int = 160
    stream: bool = False


class SpeechRequest(BaseModel):
    model: str | None = None
    input: str = Field(..., min_length=1, max_length=1200)
    voice: str = "Vivian"
    language: str | None = None
    speed: float = 1.05
    instruct: str | None = None
    response_format: str = "wav"
    streaming_interval: float = 0.45


def _flatten_content(content: Any) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts: list[str] = []
        for item in content:
            if isinstance(item, dict) and item.get("type") in ("text", "input_text", "output_text"):
                text = item.get("text") or item.get("content")
                if isinstance(text, str):
                    parts.append(text)
        return "\n".join(parts)
    return str(content)


def _decode_image_source(raw: Any, max_edge: int = 1024) -> Any:
    """Decodes a data URI or local file path into an RGB PIL.Image bounded by `max_edge`."""
    from PIL import Image, ImageOps

    if isinstance(raw, dict):
        raw = raw.get("url") or raw.get("path") or raw.get("data")
    if not isinstance(raw, str) or not raw.strip():
        raise ValueError("Empty image source")
    src = raw.strip()
    if src.startswith("data:image/"):
        if "," not in src:
            raise ValueError("Invalid data URI image payload")
        _, b64_part = src.split(",", 1)
        img = Image.open(io.BytesIO(base64.b64decode(b64_part)))
    elif src.startswith(("http://", "https://")):
        raise ValueError("Remote HTTP image URLs are disabled for local-only privacy; pass base64 data URI")
    else:
        img = Image.open(src)
    img = ImageOps.exif_transpose(img).convert("RGB")
    if max_edge > 0 and max(img.width, img.height) > max_edge:
        ratio = max_edge / float(max(img.width, img.height))
        img = img.resize(
            (max(1, int(round(img.width * ratio))), max(1, int(round(img.height * ratio)))),
            Image.Resampling.LANCZOS,
        )
    return img


def _extract_messages_and_images(raw_messages: list[ChatMessage]) -> tuple[list[dict[str, Any]], list[Any]]:
    """Parses OpenAI-compatible text or multimodal messages into normalized messages + decoded PIL images."""
    normalized: list[dict[str, Any]] = []
    images: list[Any] = []
    for msg in raw_messages:
        content = msg.content
        if isinstance(content, list):
            parts: list[dict[str, Any]] = []
            has_image = False
            for item in content:
                if not isinstance(item, dict):
                    continue
                kind = item.get("type")
                if kind in ("image_url", "input_image", "image"):
                    raw_src = item.get("image_url") if kind == "image_url" else (item.get("image") or item.get("url") or item.get("image_url"))
                    images.append(_decode_image_source(raw_src))
                    parts.append({"type": "image"})
                    has_image = True
                elif kind in ("text", "input_text", "output_text"):
                    text = item.get("text") or item.get("content")
                    if isinstance(text, str) and text:
                        parts.append({"type": "text", "text": text})
            if has_image:
                normalized.append({"role": msg.role, "content": parts})
            else:
                text_joined = "\n".join(p["text"] for p in parts if p.get("type") == "text")
                normalized.append({"role": msg.role, "content": text_joined})
        else:
            normalized.append({"role": msg.role, "content": _flatten_content(content)})
    return normalized, images


def _detect_language(text: str, explicit: str | None) -> str:
    if explicit and explicit.strip():
        return explicit.strip()
    cjk = sum(1 for ch in text if "\u4e00" <= ch <= "\u9fff")
    latin = sum(1 for ch in text if ("a" <= ch.lower() <= "z"))
    if cjk == 0 and latin >= 3:
        return "English"
    return "Chinese"


def _clone_prompt_cache(base_cache: list[Any]) -> list[Any]:
    """Mutation-safe shallow clone of MLX prompt cache (supports both KVCache and Qwen3.5 ArraysCache).

    Trims any preallocated KVCache tail down to exact `offset` so the next `update_and_fetch`
    concatenates into a new buffer and never mutates the cached base snapshot.
    """
    cloned: list[Any] = []
    for c in base_cache:
        cls = type(c)
        inst = cls.__new__(cls)
        if hasattr(c, "keys") and hasattr(c, "values") and hasattr(c, "offset"):
            k = c.keys
            v = c.values
            if k is not None and c.offset < k.shape[2]:
                k = k[..., : c.offset, :]
            if v is not None and c.offset < v.shape[2]:
                v = v[..., : c.offset, :]
            inst.keys = k
            inst.values = v
            inst.offset = c.offset
            if hasattr(c, "step"):
                inst.step = c.step
        elif hasattr(c, "cache") and isinstance(c.cache, list):
            inst.cache = list(c.cache)
            inst.left_padding = getattr(c, "left_padding", None)
            inst.lengths = getattr(c, "lengths", None)
        else:
            inst = copy.deepcopy(c)
        cloned.append(inst)
    return cloned


def _float_audio_to_s16le(arr: np.ndarray, trim_leading: bool = False, trim_trailing: bool = False, sample_rate: int = 24000) -> bytes:
    if arr.size == 0:
        return b""
    audio = np.asarray(arr, dtype=np.float32).reshape(-1)
    if trim_leading or trim_trailing:
        non_silent = np.where(np.abs(audio) > 0.008)[0]
        if non_silent.size == 0:
            return b""
        start_idx = max(0, int(non_silent[0]) - int(sample_rate * 0.015)) if trim_leading else 0
        end_idx = min(audio.size, int(non_silent[-1]) + int(sample_rate * 0.06)) if trim_trailing else audio.size
        audio = audio[start_idx:end_idx]
        if audio.size == 0:
            return b""
    peak = float(np.max(np.abs(audio)))
    if peak > 0.98:
        audio = audio * (0.95 / peak)
    pcm16 = np.clip(audio * 32767.0, -32768.0, 32767.0).astype("<i2")
    return pcm16.tobytes()


class MLXVoiceBrainEngine:
    def __init__(self, llm_dir: Path, tts_dir: Path, load_tts: bool = True) -> None:
        self.llm_dir = llm_dir
        self.tts_dir = tts_dir
        self.load_tts_enabled = load_tts

        self._gpu_executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="mlx-gpu")
        self._gpu_lock = threading.Lock()
        self._cancel_lock = threading.Lock()
        self._active_tts_cancel: threading.Event | None = None
        self._active_llm_cancel: threading.Event | None = None

        self.llm_backend: str | None = None  # "mlx_lm" or "mlx_vlm"
        self.llm_model: Any = None
        self.llm_tokenizer: Any = None
        self.llm_processor: Any = None
        self.llm_config: Any = None
        self.llm_vision_ready: bool = False
        self.llm_error: str | None = None

        # Pre-computed static system-prompt prefix cache (safe for hybrid Qwen3.5 ArraysCache + KVCache)
        self._sys_cache_text: str | None = None
        self._sys_cache_tokens: list[int] | None = None
        self._sys_base_cache: list[Any] | None = None

        self.tts_model: Any = None
        self.tts_sample_rate: int = 24000
        self.tts_error: str | None = None

        self.loading_status: str = "initializing"
        self._ready_event = threading.Event()

    def register_tts_cancel(self, event: threading.Event) -> None:
        with self._cancel_lock:
            if self._active_tts_cancel is not None and self._active_tts_cancel is not event:
                self._active_tts_cancel.set()
            self._active_tts_cancel = event

    def clear_tts_cancel(self, event: threading.Event) -> None:
        with self._cancel_lock:
            if self._active_tts_cancel is event:
                self._active_tts_cancel = None

    def cancel_active_tts(self) -> bool:
        with self._cancel_lock:
            if self._active_tts_cancel is not None:
                self._active_tts_cancel.set()
                return True
            return False

    def register_llm_cancel(self, event: threading.Event) -> None:
        with self._cancel_lock:
            if self._active_tts_cancel is not None:
                self._active_tts_cancel.set()
            if self._active_llm_cancel is not None and self._active_llm_cancel is not event:
                self._active_llm_cancel.set()
            self._active_llm_cancel = event

    def clear_llm_cancel(self, event: threading.Event) -> None:
        with self._cancel_lock:
            if self._active_llm_cancel is event:
                self._active_llm_cancel = None

    @property
    def llm_ready(self) -> bool:
        return self.llm_model is not None

    @property
    def vision_ready(self) -> bool:
        return self.llm_ready and self.llm_vision_ready

    @property
    def tts_ready(self) -> bool:
        return self.tts_model is not None

    @property
    def kv_cache_tokens(self) -> int:
        return len(self._sys_cache_tokens) if self._sys_cache_tokens else 0

    def load_all_sync(self) -> None:
        with self._gpu_lock:
            self.loading_status = "loading_llm"
            self._load_llm()
            if self.load_tts_enabled:
                self.loading_status = "loading_tts"
                self._load_tts()
            self.loading_status = "warming_up"
        # Warm up Metal shaders once on startup so the user's first spoken turn has zero JIT compile delay.
        if self.llm_ready:
            try:
                for _ in self.stream_chat_tokens(
                    [{"role": "user", "content": "你好"}],
                    max_tokens=4,
                    temperature=0.0,
                ):
                    break
            except Exception as exc:
                print(f"[mlx-voice-brain] LLM warmup skipped: {exc}", flush=True)
        if self.tts_ready:
            try:
                for _ in self.stream_speech_pcm_sync("好。", voice="Vivian", language="Chinese", speed=1.05, instruct=None):
                    break
            except Exception as exc:
                print(f"[mlx-voice-brain] TTS warmup skipped: {exc}", flush=True)
        self.loading_status = "ready" if self.llm_ready else "degraded"
        self._ready_event.set()
        print(
            f"[mlx-voice-brain] Ready (llm={self.llm_ready}, vision={self.vision_ready}, backend={self.llm_backend}, tts={self.tts_ready})",
            flush=True,
        )

    def _model_has_vision_config(self) -> bool:
        cfg_path = self.llm_dir / "config.json"
        if not cfg_path.exists():
            return False
        try:
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            return bool(cfg.get("vision_config") or cfg.get("image_token_id"))
        except Exception:
            return False

    def _load_llm_vlm(self, t0: float) -> bool:
        try:
            import mlx_vlm

            model, processor = mlx_vlm.load(str(self.llm_dir))
            self.llm_model = model
            self.llm_processor = processor
            self.llm_tokenizer = getattr(processor, "tokenizer", processor)
            cfg_path = self.llm_dir / "config.json"
            if cfg_path.exists():
                self.llm_config = json.loads(cfg_path.read_text(encoding="utf-8"))
            else:
                self.llm_config = getattr(model, "config", None)
            self.llm_backend = "mlx_vlm"
            self.llm_vision_ready = (
                getattr(model, "vision_tower", None) is not None
                or getattr(model, "vision_model", None) is not None
            )
            self.llm_error = None
            print(
                f"[mlx-voice-brain] Loaded LLM via mlx_vlm ({self.llm_dir.name}, vision={self.llm_vision_ready}) "
                f"in {time.perf_counter() - t0:.2f}s",
                flush=True,
            )
            return True
        except Exception as exc_vlm:
            self.llm_error = f"mlx_vlm load failed: {exc_vlm}"
            print(f"[mlx-voice-brain] {self.llm_error}", flush=True)
            return False

    def _load_llm_text_only(self, t0: float) -> bool:
        try:
            import mlx_lm

            model, tokenizer = mlx_lm.load(str(self.llm_dir))
            self.llm_model = model
            self.llm_tokenizer = tokenizer
            self.llm_processor = None
            self.llm_config = None
            self.llm_backend = "mlx_lm"
            self.llm_vision_ready = False
            self.llm_error = None
            print(
                f"[mlx-voice-brain] Loaded LLM via mlx_lm ({self.llm_dir.name}) in {time.perf_counter() - t0:.2f}s",
                flush=True,
            )
            return True
        except Exception as exc_lm:
            self.llm_error = f"mlx_lm load failed: {exc_lm}"
            print(f"[mlx-voice-brain] {self.llm_error}", flush=True)
            return False

    def _load_llm(self) -> None:
        if not self.llm_dir.exists():
            self.llm_error = f"LLM directory not found: {self.llm_dir}"
            print(f"[mlx-voice-brain] {self.llm_error}", flush=True)
            return
        t0 = time.perf_counter()
        # Native multimodal checkpoints (e.g. Qwen3.5-4B) prefer mlx_vlm so a single resident model
        # serves both KV-cached fast text turns and on-demand local vision inspection with zero duplicate RAM.
        if self._model_has_vision_config():
            if self._load_llm_vlm(t0):
                return
            print("[mlx-voice-brain] Falling back to text-only mlx_lm...", flush=True)
            self._load_llm_text_only(t0)
            return

        if self._load_llm_text_only(t0):
            return
        print("[mlx-voice-brain] Trying mlx_vlm fallback...", flush=True)
        self._load_llm_vlm(t0)

    def _load_tts(self) -> None:
        if not self.tts_dir.exists():
            self.tts_error = f"TTS directory not found: {self.tts_dir}"
            print(f"[mlx-voice-brain] {self.tts_error}", flush=True)
            return
        t0 = time.perf_counter()
        try:
            from mlx_audio.tts.utils import load_model

            model = load_model(str(self.tts_dir))
            self.tts_model = model
            self.tts_sample_rate = int(getattr(model, "sample_rate", 24000) or 24000)
            self.tts_error = None
            print(
                f"[mlx-voice-brain] Loaded TTS via mlx_audio ({self.tts_dir.name}, sr={self.tts_sample_rate}) "
                f"in {time.perf_counter() - t0:.2f}s",
                flush=True,
            )
        except Exception as exc:
            self.tts_error = f"Failed to load TTS from {self.tts_dir}: {exc}"
            print(f"[mlx-voice-brain] {self.tts_error}", flush=True)

    def _format_prompt(
        self,
        messages: list[dict[str, Any]],
        add_generation_prompt: bool = True,
        num_images: int = 0,
    ) -> str:
        if num_images > 0 and self.llm_backend == "mlx_vlm" and self.llm_processor is not None and self.llm_config is not None:
            from mlx_vlm.prompt_utils import apply_chat_template

            try:
                return apply_chat_template(
                    self.llm_processor,
                    self.llm_config,
                    messages,
                    add_generation_prompt=add_generation_prompt,
                    num_images=num_images,
                    enable_thinking=False,
                )
            except TypeError:
                return apply_chat_template(
                    self.llm_processor,
                    self.llm_config,
                    messages,
                    add_generation_prompt=add_generation_prompt,
                    num_images=num_images,
                )

        tok = self.llm_tokenizer
        if tok is not None and hasattr(tok, "apply_chat_template"):
            try:
                return tok.apply_chat_template(
                    messages,
                    tokenize=False,
                    add_generation_prompt=add_generation_prompt,
                    enable_thinking=False,
                )
            except TypeError:
                return tok.apply_chat_template(
                    messages,
                    tokenize=False,
                    add_generation_prompt=add_generation_prompt,
                )
        lines = [f"{m['role']}: {m['content']}" for m in messages]
        if add_generation_prompt:
            lines.append("assistant:")
        return "\n".join(lines)

    def _compute_static_system_prefix(
        self, messages: list[dict[str, Any]], full_prompt: str
    ) -> tuple[str, list[int], list[int]] | None:
        if not messages or messages[0].get("role") != "system":
            return None
        sys_content = messages[0].get("content", "")
        if not isinstance(sys_content, str) or len(sys_content) < 40:
            return None
        tok = self.llm_tokenizer
        if tok is None:
            return None
        probe_a = self._format_prompt([messages[0], {"role": "user", "content": "ALPHA_PROBE"}], add_generation_prompt=False)
        probe_b = self._format_prompt([messages[0], {"role": "user", "content": "OMEGA_PROBE"}], add_generation_prompt=False)
        common_len = 0
        for ch_a, ch_b in zip(probe_a, probe_b):
            if ch_a != ch_b:
                break
            common_len += 1
        sys_prefix_str = probe_a[:common_len]
        if not sys_prefix_str or not full_prompt.startswith(sys_prefix_str):
            return None
        full_tokens = tok.encode(full_prompt)
        prefix_tokens = tok.encode(sys_prefix_str)
        if len(prefix_tokens) < 16 or len(full_tokens) <= len(prefix_tokens):
            return None
        if full_tokens[: len(prefix_tokens)] != prefix_tokens:
            return None
        return sys_prefix_str, prefix_tokens, full_tokens

    def _prepare_cached_prompt(
        self, messages: list[dict[str, Any]], full_prompt: str
    ) -> tuple[list[int] | str, list[Any] | None]:
        """Reuses prefilled KV/ArraysCache for an invariant leading `system` prompt on `mlx_lm`."""
        if self.llm_backend != "mlx_lm":
            return full_prompt, None
        try:
            import mlx.core as mx
            from mlx_lm.models import cache as lm_cache

            computed = self._compute_static_system_prefix(messages, full_prompt)
            if computed is None:
                return full_prompt, None
            sys_prefix_str, prefix_tokens, full_tokens = computed

            if self._sys_cache_text != sys_prefix_str or self._sys_base_cache is None:
                t0 = time.perf_counter()
                base_cache = lm_cache.make_prompt_cache(self.llm_model)
                _ = self.llm_model(mx.array(prefix_tokens)[None], cache=base_cache)
                mx.eval([c.state for c in base_cache])
                self._sys_cache_text = sys_prefix_str
                self._sys_cache_tokens = list(prefix_tokens)
                self._sys_base_cache = base_cache
                _safe_log(
                    f"[mlx-voice-brain] Built static system KV-cache ({len(prefix_tokens)} tokens) "
                    f"in {(time.perf_counter() - t0) * 1000:.0f}ms"
                )

            turn_cache = _clone_prompt_cache(self._sys_base_cache)
            suffix_tokens = full_tokens[len(prefix_tokens) :]
            return suffix_tokens, turn_cache
        except Exception as exc:
            _safe_log(f"[mlx-voice-brain] KV-cache reuse skipped: {exc}")
            return full_prompt, None

    def _prepare_vlm_text_cache_state(
        self, messages: list[dict[str, Any]], full_prompt: str
    ) -> Any:
        """Reuses prefilled static system-prompt KV/ArraysCache on `mlx_vlm` for zero-regression text turns."""
        if self.llm_backend != "mlx_vlm" or not hasattr(self.llm_model, "language_model"):
            return None
        try:
            import mlx.core as mx
            from mlx_vlm.generate.common import PromptCacheState
            from mlx_vlm.models import cache as vlm_cache

            computed = self._compute_static_system_prefix(messages, full_prompt)
            if computed is None:
                return None
            sys_prefix_str, prefix_tokens, _ = computed

            if self._sys_cache_text != sys_prefix_str or self._sys_base_cache is None:
                t0 = time.perf_counter()
                lm = self.llm_model.language_model
                base_cache = vlm_cache.make_prompt_cache(lm)
                _ = lm(mx.array(prefix_tokens)[None], cache=base_cache)
                mx.eval([c.state for c in base_cache])
                self._sys_cache_text = sys_prefix_str
                self._sys_cache_tokens = list(prefix_tokens)
                self._sys_base_cache = base_cache
                _safe_log(
                    f"[mlx-voice-brain] Built VLM static system KV-cache ({len(prefix_tokens)} tokens) "
                    f"in {(time.perf_counter() - t0) * 1000:.0f}ms"
                )

            state = PromptCacheState()
            state.update(list(self._sys_cache_tokens), _clone_prompt_cache(self._sys_base_cache))
            return state
        except Exception as exc:
            _safe_log(f"[mlx-voice-brain] VLM text KV-cache reuse skipped: {exc}")
            return None

    def stream_chat_tokens(
        self,
        messages: list[dict[str, Any]],
        max_tokens: int,
        temperature: float,
        images: list[Any] | None = None,
        cancel_event: threading.Event | None = None,
    ) -> Iterator[str]:
        if not self.llm_ready:
            raise RuntimeError(self.llm_error or "LLM is not ready")

        active_images = images or []
        if active_images and not self.vision_ready:
            raise RuntimeError("Local MLX vision is unavailable on the current backend")

        full_prompt = self._format_prompt(
            messages,
            add_generation_prompt=True,
            num_images=len(active_images),
        )
        with self._gpu_lock:
            if cancel_event is not None and cancel_event.is_set():
                return
            if self.llm_backend == "mlx_lm":
                import mlx_lm
                from mlx_lm.sample_utils import make_sampler

                prompt_arg, turn_cache = self._prepare_cached_prompt(messages, full_prompt)
                sampler = make_sampler(temp=max(0.0, float(temperature)), top_p=0.9)
                kwargs: dict[str, Any] = {
                    "prompt": prompt_arg,
                    "max_tokens": max_tokens,
                    "sampler": sampler,
                }
                if turn_cache is not None:
                    kwargs["prompt_cache"] = turn_cache

                for response in mlx_lm.stream_generate(
                    self.llm_model,
                    self.llm_tokenizer,
                    **kwargs,
                ):
                    if cancel_event is not None and cancel_event.is_set():
                        break
                    piece = getattr(response, "text", None)
                    if piece:
                        yield piece
            elif self.llm_backend == "mlx_vlm":
                import mlx_vlm

                vlm_kwargs: dict[str, Any] = {
                    "prompt": full_prompt,
                    "image": active_images if active_images else None,
                    "max_tokens": max_tokens,
                    "temperature": max(0.0, float(temperature)),
                    "top_p": 0.9,
                    "enable_thinking": False,
                }
                if not active_images:
                    cache_state = self._prepare_vlm_text_cache_state(messages, full_prompt)
                    if cache_state is not None:
                        vlm_kwargs["prompt_cache_state"] = cache_state

                for response in mlx_vlm.stream_generate(
                    self.llm_model,
                    self.llm_processor,
                    **vlm_kwargs,
                ):
                    if cancel_event is not None and cancel_event.is_set():
                        break
                    piece = getattr(response, "text", None)
                    if piece:
                        yield piece
            else:
                raise RuntimeError("No active LLM backend")

    def stream_speech_pcm_sync(
        self,
        text: str,
        voice: str,
        language: str | None,
        speed: float,
        instruct: str | None,
        streaming_interval: float = 0.45,
        cancel_event: threading.Event | None = None,
    ) -> Iterator[bytes]:
        """Yields low-latency 24kHz mono s16le PCM byte chunks as Qwen3-TTS generates them."""
        if not self.tts_ready:
            raise RuntimeError(self.tts_error or "TTS is not ready")

        lang = _detect_language(text, language)
        max_audio_tokens = min(220, max(28, int(len(text) * 4.5) + 12))
        style_instruct = instruct or ("语速自然稍快、简洁清晰" if lang == "Chinese" else "Speak briskly and naturally.")
        interval = max(0.3, min(1.2, float(streaming_interval)))

        with self._gpu_lock:
            if cancel_event is not None and cancel_event.is_set():
                return
            sample_rate = self.tts_sample_rate
            if hasattr(self.tts_model, "generate_custom_voice"):
                results = self.tts_model.generate_custom_voice(
                    text=text,
                    speaker=voice,
                    language=lang,
                    instruct=style_instruct,
                    max_tokens=max_audio_tokens,
                    verbose=False,
                    stream=True,
                    streaming_interval=interval,
                )
            else:
                results = self.tts_model.generate(
                    text=text,
                    voice=voice,
                    speed=speed,
                    max_tokens=max_audio_tokens,
                    verbose=False,
                )

            emitted_first = False
            for item in results:
                if cancel_event is not None and cancel_event.is_set():
                    break
                arr = getattr(item, "audio", item)
                sr = getattr(item, "sample_rate", None)
                if sr:
                    sample_rate = int(sr)
                is_final = bool(getattr(item, "is_final_chunk", False))
                np_arr = np.asarray(arr, dtype=np.float32).reshape(-1)
                if np_arr.size == 0:
                    continue
                pcm = _float_audio_to_s16le(
                    np_arr,
                    trim_leading=not emitted_first,
                    trim_trailing=is_final,
                    sample_rate=sample_rate,
                )
                if pcm:
                    emitted_first = True
                    yield pcm

    def synthesize_wav_sync(
        self,
        text: str,
        voice: str,
        language: str | None,
        speed: float,
        instruct: str | None,
    ) -> bytes:
        if not self.tts_ready:
            raise RuntimeError(self.tts_error or "TTS is not ready")

        lang = _detect_language(text, language)
        max_audio_tokens = min(220, max(28, int(len(text) * 4.5) + 12))
        style_instruct = instruct or ("语速自然稍快、简洁清晰" if lang == "Chinese" else "Speak briskly and naturally.")

        with self._gpu_lock:
            audio_chunks: list[np.ndarray] = []
            sample_rate = self.tts_sample_rate

            if hasattr(self.tts_model, "generate_custom_voice"):
                results = self.tts_model.generate_custom_voice(
                    text=text,
                    speaker=voice,
                    language=lang,
                    instruct=style_instruct,
                    max_tokens=max_audio_tokens,
                    verbose=False,
                )
            else:
                results = self.tts_model.generate(
                    text=text,
                    voice=voice,
                    speed=speed,
                    max_tokens=max_audio_tokens,
                    verbose=False,
                )

            for item in results:
                arr = getattr(item, "audio", item)
                sr = getattr(item, "sample_rate", None)
                if sr:
                    sample_rate = int(sr)
                np_arr = np.asarray(arr, dtype=np.float32).reshape(-1)
                if np_arr.size > 0:
                    audio_chunks.append(np_arr)

            if not audio_chunks:
                raise RuntimeError("TTS model produced empty audio")

            merged = np.concatenate(audio_chunks, axis=0)
            non_silent = np.where(np.abs(merged) > 0.008)[0]
            if non_silent.size > 0:
                end_idx = min(merged.size, int(non_silent[-1]) + int(sample_rate * 0.08))
                start_idx = max(0, int(non_silent[0]) - int(sample_rate * 0.02))
                merged = merged[start_idx:end_idx]

            peak = float(np.max(np.abs(merged)))
            if peak > 0.98:
                merged = merged * (0.95 / peak)

            buf = io.BytesIO()
            sf.write(buf, merged, sample_rate, format="WAV", subtype="PCM_16")
            return buf.getvalue()

    async def synthesize_wav(
        self,
        text: str,
        voice: str,
        language: str | None,
        speed: float,
        instruct: str | None,
    ) -> bytes:
        loop = asyncio.get_running_loop()
        return await loop.run_in_executor(
            self._gpu_executor,
            self.synthesize_wav_sync,
            text,
            voice,
            language,
            speed,
            instruct,
        )


def create_app(engine: MLXVoiceBrainEngine) -> FastAPI:
    app = FastAPI(title="VoiceDesk MLX Voice Brain", version="0.2.0")

    @app.on_event("startup")
    async def _startup() -> None:
        threading.Thread(target=engine.load_all_sync, name="mlx-loader", daemon=True).start()

    @app.get("/health")
    async def health() -> JSONResponse:
        return JSONResponse(
            {
                "ok": engine.llm_ready,
                "llm_ready": engine.llm_ready,
                "vision_ready": engine.vision_ready,
                "tts_ready": engine.tts_ready,
                "streaming_tts": engine.tts_ready,
                "tts_sample_rate": engine.tts_sample_rate,
                "kv_cache_tokens": engine.kv_cache_tokens,
                "llm_backend": engine.llm_backend,
                "llm_model": engine.llm_dir.name,
                "tts_model": engine.tts_dir.name,
                "models_dir": str(engine.llm_dir.parent),
                "loading_status": engine.loading_status,
                "llm_error": engine.llm_error,
                "tts_error": engine.tts_error,
            }
        )

    @app.post("/v1/chat/completions")
    async def chat_completions(req: ChatCompletionRequest, http_request: Request) -> Response:
        if not engine.llm_ready:
            raise HTTPException(
                status_code=503,
                detail=f"Local MLX Fast Brain not ready ({engine.loading_status}): {engine.llm_error or 'loading'}",
            )

        try:
            messages, images = _extract_messages_and_images(req.messages)
        except Exception as exc:
            raise HTTPException(status_code=400, detail=f"Invalid multimodal message payload: {exc}") from exc

        if images and not engine.vision_ready:
            raise HTTPException(
                status_code=503,
                detail="Local MLX vision is unavailable (model loaded without vision tower)",
            )

        completion_id = f"chatcmpl-{uuid.uuid4().hex[:12]}"
        created = int(time.time())
        model_name = req.model or engine.llm_dir.name

        if not req.stream:
            loop = asyncio.get_running_loop()

            def _run_full() -> str:
                return "".join(
                    engine.stream_chat_tokens(
                        messages,
                        max_tokens=req.max_tokens,
                        temperature=req.temperature,
                        images=images,
                    )
                )

            text = await loop.run_in_executor(engine._gpu_executor, _run_full)
            return JSONResponse(
                {
                    "id": completion_id,
                    "object": "chat.completion",
                    "created": created,
                    "model": model_name,
                    "choices": [
                        {
                            "index": 0,
                            "message": {"role": "assistant", "content": text},
                            "finish_reason": "stop",
                        }
                    ],
                }
            )

        token_queue: queue.Queue[str | Exception | None] = queue.Queue()
        cancel_event = threading.Event()
        # Preempt any stale TTS / earlier LLM turn immediately on barge-in so Metal GPU frees at once.
        engine.register_llm_cancel(cancel_event)

        def _producer() -> None:
            try:
                for piece in engine.stream_chat_tokens(
                    messages,
                    max_tokens=req.max_tokens,
                    temperature=req.temperature,
                    images=images,
                    cancel_event=cancel_event,
                ):
                    if cancel_event.is_set():
                        break
                    token_queue.put(piece)
            except Exception as exc:
                token_queue.put(exc)
            finally:
                engine.clear_llm_cancel(cancel_event)
                token_queue.put(None)

        engine._gpu_executor.submit(_producer)

        async def _sse_stream():
            try:
                while True:
                    if await http_request.is_disconnected():
                        cancel_event.set()
                        break
                    try:
                        item = await asyncio.to_thread(token_queue.get, True, 0.05)
                    except queue.Empty:
                        continue
                    if item is None:
                        done_chunk = {
                            "id": completion_id,
                            "object": "chat.completion.chunk",
                            "created": created,
                            "model": model_name,
                            "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                        }
                        yield f"data: {json.dumps(done_chunk, ensure_ascii=False)}\n\n"
                        yield "data: [DONE]\n\n"
                        break
                    if isinstance(item, Exception):
                        err_chunk = {"error": {"message": str(item)}}
                        yield f"data: {json.dumps(err_chunk, ensure_ascii=False)}\n\n"
                        yield "data: [DONE]\n\n"
                        break
                    chunk = {
                        "id": completion_id,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": model_name,
                        "choices": [{"index": 0, "delta": {"content": item}, "finish_reason": None}],
                    }
                    yield f"data: {json.dumps(chunk, ensure_ascii=False)}\n\n"
            finally:
                cancel_event.set()
                engine.clear_llm_cancel(cancel_event)

        return StreamingResponse(_sse_stream(), media_type="text/event-stream")

    @app.post("/v1/audio/speech/cancel")
    async def audio_speech_cancel() -> JSONResponse:
        cancelled = engine.cancel_active_tts()
        return JSONResponse({"ok": True, "cancelled": cancelled})

    @app.post("/v1/audio/speech/stream")
    async def audio_speech_stream(req: SpeechRequest, http_request: Request) -> Response:
        if not engine.tts_ready:
            raise HTTPException(
                status_code=503,
                detail=f"Local MLX TTS not ready ({engine.loading_status}): {engine.tts_error or 'loading'}",
            )

        pcm_queue: queue.Queue[bytes | Exception | None] = queue.Queue()
        cancel_event = threading.Event()
        engine.register_tts_cancel(cancel_event)

        def _producer() -> None:
            try:
                for chunk in engine.stream_speech_pcm_sync(
                    text=req.input,
                    voice=req.voice,
                    language=req.language,
                    speed=req.speed,
                    instruct=req.instruct,
                    streaming_interval=req.streaming_interval,
                    cancel_event=cancel_event,
                ):
                    if cancel_event.is_set():
                        break
                    pcm_queue.put(chunk)
            except Exception as exc:
                pcm_queue.put(exc)
            finally:
                engine.clear_tts_cancel(cancel_event)
                pcm_queue.put(None)

        engine._gpu_executor.submit(_producer)

        async def _pcm_stream():
            try:
                while True:
                    if await http_request.is_disconnected():
                        cancel_event.set()
                        break
                    try:
                        item = await asyncio.to_thread(pcm_queue.get, True, 0.05)
                    except queue.Empty:
                        continue
                    if item is None:
                        break
                    if isinstance(item, Exception):
                        _safe_log(f"[mlx-voice-brain] Streaming TTS error: {item}")
                        break
                    yield item
            finally:
                cancel_event.set()
                engine.clear_tts_cancel(cancel_event)

        return StreamingResponse(
            _pcm_stream(),
            media_type="audio/pcm",
            headers={
                "X-Audio-Sample-Rate": str(engine.tts_sample_rate),
                "X-Audio-Channels": "1",
                "X-Audio-Bits-Per-Sample": "16",
                "Cache-Control": "no-store",
            },
        )

    @app.post("/v1/audio/speech")
    async def audio_speech(req: SpeechRequest) -> Response:
        if not engine.tts_ready:
            raise HTTPException(
                status_code=503,
                detail=f"Local MLX TTS not ready ({engine.loading_status}): {engine.tts_error or 'loading'}",
            )
        try:
            wav_bytes = await engine.synthesize_wav(
                text=req.input,
                voice=req.voice,
                language=req.language,
                speed=req.speed,
                instruct=req.instruct,
            )
        except Exception as exc:
            raise HTTPException(status_code=500, detail=f"TTS synthesis failed: {exc}") from exc
        return Response(content=wav_bytes, media_type="audio/wav")

    return app


def main() -> None:
    parser = argparse.ArgumentParser(description="VoiceDesk Local MLX Fast Brain + Streaming Neural TTS Server")
    parser.add_argument("--host", default=os.environ.get("VOICEDESK_FAST_BRAIN_HOST", "127.0.0.1"))
    parser.add_argument("--port", type=int, default=int(os.environ.get("VOICEDESK_FAST_BRAIN_PORT", "11435")))
    parser.add_argument("--llm-dir", default=os.environ.get("VOICEDESK_LLM_DIRNAME", DEFAULT_LLM_DIRNAME))
    parser.add_argument("--tts-dir", default=os.environ.get("VOICEDESK_TTS_DIRNAME", DEFAULT_TTS_DIRNAME))
    parser.add_argument("--no-tts", action="store_true")
    args = parser.parse_args()

    root = models_root()
    llm_path = Path(args.llm_dir) if Path(args.llm_dir).is_absolute() else (root / args.llm_dir)
    tts_path = Path(args.tts_dir) if Path(args.tts_dir).is_absolute() else (root / args.tts_dir)

    engine = MLXVoiceBrainEngine(llm_dir=llm_path, tts_dir=tts_path, load_tts=not args.no_tts)
    app = create_app(engine)
    uvicorn.run(app, host=args.host, port=args.port, log_level="warning")


if __name__ == "__main__":
    main()
