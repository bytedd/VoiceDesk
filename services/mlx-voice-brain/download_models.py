"""Download local MLX Fast Brain & Neural TTS models directly into `<repo>/LLM_Models/`."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
from huggingface_hub import snapshot_download

DEFAULT_LLM_REPO = "mlx-community/Qwen3.5-4B-MLX-4bit"
DEFAULT_LLM_DIRNAME = "Qwen3.5-4B-MLX-4bit"

DEFAULT_TTS_REPO = "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit"
DEFAULT_TTS_DIRNAME = "Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit"


def repo_root() -> Path:
    return Path(__file__).resolve().parents[2]


def models_root() -> Path:
    env_dir = os.environ.get("VOICEDESK_MODELS_ROOT", "").strip()
    if env_dir:
        return Path(env_dir).expanduser().resolve()
    return repo_root() / "LLM_Models"


def ensure_model(repo_id: str, local_dir: Path) -> Path:
    local_dir.mkdir(parents=True, exist_ok=True)
    config_file = local_dir / "config.json"
    has_weights = any(local_dir.glob("*.safetensors"))
    if config_file.exists() and has_weights:
        print(f"[mlx-voice-brain] Already present: {local_dir}", flush=True)
        return local_dir

    print(f"[mlx-voice-brain] Downloading {repo_id} -> {local_dir} ...", flush=True)
    snapshot_download(
        repo_id=repo_id,
        local_dir=str(local_dir),
    )
    print(f"[mlx-voice-brain] Downloaded: {local_dir}", flush=True)
    return local_dir


def main() -> None:
    parser = argparse.ArgumentParser(description="Download MLX models into LLM_Models/")
    parser.add_argument("--llm-repo", default=os.environ.get("VOICEDESK_LLM_REPO", DEFAULT_LLM_REPO))
    parser.add_argument("--llm-dir", default=os.environ.get("VOICEDESK_LLM_DIRNAME", DEFAULT_LLM_DIRNAME))
    parser.add_argument("--tts-repo", default=os.environ.get("VOICEDESK_TTS_REPO", DEFAULT_TTS_REPO))
    parser.add_argument("--tts-dir", default=os.environ.get("VOICEDESK_TTS_DIRNAME", DEFAULT_TTS_DIRNAME))
    parser.add_argument("--skip-tts", action="store_true")
    parser.add_argument("--skip-llm", action="store_true")
    args = parser.parse_args()

    root = models_root()
    root.mkdir(parents=True, exist_ok=True)
    if not args.skip_llm:
        ensure_model(args.llm_repo, root / args.llm_dir)
    if not args.skip_tts:
        ensure_model(args.tts_repo, root / args.tts_dir)


if __name__ == "__main__":
    main()
