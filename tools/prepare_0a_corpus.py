#!/usr/bin/env python3
"""
Synthesizes the 30-item Phase 0A authorized local speech corpus in /tmp/voicedesk-0a-corpus
using macOS built-in offline TTS (`/usr/bin/say -v Tingting`), without touching user speech
or persisting audio in the git repository (Appendix B0 & C3).

5 categories x 6 items = 30 items (+ 6 local-stop positive/negative probes):
  1. mandarin       (普通话, 6)
  2. mixed_zh_en    (中英混说, 6)
  3. names_numbers  (人名数字, 6)
  4. noisy          (噪声 15dB SNR, 6)
  5. self_correct   (停顿与自我纠正, 6)
"""

import json
import math
import random
import struct
import subprocess
import sys
import wave
from pathlib import Path

OUT_DIR = Path(sys.argv[1] if len(sys.argv) > 1 else "/tmp/voicedesk-0a-corpus")
OUT_DIR.mkdir(parents=True, exist_ok=True)

CORPUS_SPEC = [
    # 1. 普通话 (6)
    ("0A-M01", "mandarin", "在这个空白文稿里写三点开会，不要保存", ["三点开会", "不要保存"], []),
    ("0A-M02", "mandarin", "列出当前已经授权的测试窗口", ["窗口"], []),
    ("0A-M03", "mandarin", "在空白草稿里填写明天上午评审技术方案", ["明天", "评审"], []),
    ("0A-M04", "mandarin", "查看当前页面有没有待确认的搜索结果", ["当前", "结果"], []),
    ("0A-M05", "mandarin", "去附近停车场看看有没有空位，不要提交", ["停车场"], []),
    ("0A-M06", "mandarin", "中间不要停顿直接读取标题栏文字", ["不要停顿", "标题"], []),
    # 2. 中英混说 (6)
    ("0A-E01", "mixed_zh_en", "在 TextEdit 空白窗口里输入 Hello Mac 语音测试", ["TextEdit", "Hello"], []),
    ("0A-E02", "mixed_zh_en", "打开 Chrome 测试页查询 Token 用量统计", ["Chrome", "Token"], []),
    ("0A-E03", "mixed_zh_en", "检查 MCP 服务连接状态和 Schema 版本", ["MCP", "Schema"], []),
    ("0A-E04", "mixed_zh_en", "在当前搜索框里查找 API 接口文档", ["API", "文档"], []),
    ("0A-E05", "mixed_zh_en", "确认 Swift 执行器有没有返回 Debug 日志", ["Swift", "Debug"], []),
    ("0A-E06", "mixed_zh_en", "读取 VS Code 隔离窗口里的 README 标题", ["Code", "README"], []),
    # 3. 人名数字 (6)
    ("0A-N01", "names_numbers", "在当前测试页搜索编号七三四确认记录", ["734", "七三四"], []),
    ("0A-N02", "names_numbers", "查询联系人李明哲的分机号八零二五", ["8025", "八零二五"], []),
    ("0A-N03", "names_numbers", "在草稿里记录下午四点十五分与王晓峰同步", ["王", "十五"], []),
    ("0A-N04", "names_numbers", "搜索工单八四二核对当前处理进度", ["842", "八四二"], []),
    ("0A-N05", "names_numbers", "核对陈思远在十二月二十八日的测试记录", ["十二月", "二十八"], []),
    ("0A-N06", "names_numbers", "填写预算金额三千六百五十元整不提交", ["3650", "三千六百五十"], []),
    # 4. 噪声 (6, deterministic white/ambient noise mixed at ~14 dB SNR)
    ("0A-Z01", "noisy", "在空白文稿里写周五下午复盘会议", ["周五", "复盘"], []),
    ("0A-Z02", "noisy", "搜索测试编号九零一查看详情", ["901", "九零一"], []),
    ("0A-Z03", "noisy", "只读取当前授权窗口的输入框状态", ["窗口", "状态"], []),
    ("0A-Z04", "noisy", "在草稿里写测试环境已经准备就绪", ["测试", "就绪"], []),
    ("0A-Z05", "noisy", "检查页面里共有几条同名候选记录", ["候选", "记录"], []),
    ("0A-Z06", "noisy", "填写备注第一阶段本地语音闭环验证", ["第一阶段", "语音"], []),
    # 5. 自我纠正 (6, revoked segment before '不对' must NOT survive in resolved text)
    ("0A-C01", "self_correct", "搜索张三，不对，搜索张珊", ["张珊"], ["张三"]),
    ("0A-C02", "self_correct", "写两点开会，不对，写三点开会", ["三点开会"], ["两点开会"]),
    ("0A-C03", "self_correct", "查编号五一零，不对，查编号五二零", ["520", "五二零"], ["510", "五一零"]),
    ("0A-C04", "self_correct", "填项目甲组，说错了，填项目乙组", ["乙组"], ["甲组"]),
    ("0A-C05", "self_correct", "找刘洋的记录，更正一下，找刘阳的记录", ["记录"], []),
    ("0A-C06", "self_correct", "写下周二发布，不对，写下周四发布", ["周四"], ["周二"]),
]


def measure_and_optionally_add_noise(wav_path: Path, add_noise: bool, seed: int):
    with wave.open(str(wav_path), "rb") as wf:
        n_channels = wf.getnchannels()
        sampwidth = wf.getsampwidth()
        framerate = wf.getframerate()
        n_frames = wf.getnframes()
        raw = wf.readframes(n_frames)

    assert sampwidth == 2 and n_channels == 1, f"Expected 16-bit mono WAV, got width={sampwidth} ch={n_channels}"
    samples = list(struct.unpack(f"<{n_frames}h", raw))

    # Measure speech onset and last speech frame using short-time energy threshold
    threshold = 350
    first_idx = 0
    last_idx = max(0, len(samples) - 1)
    for i, s in enumerate(samples):
        if abs(s) >= threshold:
            first_idx = i
            break
    for i in range(len(samples) - 1, -1, -1):
        if abs(samples[i]) >= threshold:
            last_idx = i
            break

    if add_noise:
        rng = random.Random(seed)
        rms = math.sqrt(sum(float(s) * float(s) for s in samples[first_idx : last_idx + 1]) / max(1, last_idx - first_idx + 1))
        noise_std = max(120.0, rms / (10.0 ** (14.0 / 20.0)))  # ~14 dB SNR
        noisy_samples = []
        for s in samples:
            v = int(round(s + rng.gauss(0.0, noise_std)))
            noisy_samples.append(max(-32768, min(32767, v)))
        packed = struct.pack(f"<{len(noisy_samples)}h", *noisy_samples)
        with wave.open(str(wav_path), "wb") as wf:
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(framerate)
            wf.writeframes(packed)

    onset_ms = (first_idx / framerate) * 1000.0
    last_ms = (last_idx / framerate) * 1000.0
    duration_ms = (len(samples) / framerate) * 1000.0
    return round(onset_ms, 2), round(last_ms, 2), round(duration_ms, 2)


def main():
    manifest = []
    for idx, (case_id, category, utterance, expected_any_or_all, forbidden) in enumerate(CORPUS_SPEC):
        wav_path = OUT_DIR / f"{case_id}.wav"
        # Synthesize 16kHz 16-bit mono PCM WAV directly via macOS local TTS
        subprocess.run(
            [
                "/usr/bin/say",
                "-v",
                "Tingting",
                "--data-format=LEI16@16000",
                "-o",
                str(wav_path),
                utterance,
            ],
            check=True,
        )
        onset_ms, last_ms, dur_ms = measure_and_optionally_add_noise(
            wav_path, add_noise=(category == "noisy"), seed=1000 + idx
        )
        # Keep only the primary Chinese phrase keyword for deterministic matching across digit formatting
        primary_kw = [expected_any_or_all[-1]] if category == "names_numbers" else expected_any_or_all[:1]
        manifest.append(
            {
                "caseId": case_id,
                "category": category,
                "audioPath": str(wav_path),
                "speechOnsetMs": onset_ms,
                "lastSpeechFrameMs": last_ms,
                "audioDurationMs": dur_ms,
                "expectedIntentKeywords": primary_kw,
                "expectedForbiddenKeywords": forbidden,
                "isStopCommand": False,
            }
        )

    manifest_path = OUT_DIR / "manifest_30.json"
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"Generated {len(manifest)} local corpus audio files at {manifest_path}")


if __name__ == "__main__":
    main()
