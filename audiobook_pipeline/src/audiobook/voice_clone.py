from __future__ import annotations

import subprocess
from pathlib import Path
from typing import Optional

import numpy as np
import soundfile as sf


def prepare_reference_audio(
    input_media: Path,
    output_wav: Path,
    start_sec: float = 0.0,
    duration_sec: float = 12.0,
) -> Path:
    """将任意媒体裁剪并降噪处理为 24kHz 单声道清晰参考人声 WAV。"""
    output_wav.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        "ffmpeg",
        "-nostdin",
        "-y",
        "-ss",
        str(start_sec),
        "-t",
        str(duration_sec),
        "-protocol_whitelist",
        "file",
        "-i",
        str(input_media),
        "-map",
        "0:a:0",
        "-af",
        "highpass=f=85,lowpass=f=7800,afftdn=nf=-25,loudnorm=I=-18:TP=-1.5:LRA=9",
        "-ar",
        "24000",
        "-ac",
        "1",
        str(output_wav),
    ]
    subprocess.run(cmd, check=True, timeout=20, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return output_wav


def find_clean_speech_window(
    wav_path: Path,
    target_sec: float = 12.0,
) -> tuple[float, float]:
    """在一段长音频中自动寻找语音能量连续平稳、停顿适中的最佳克隆窗口。"""
    wav, sr = sf.read(wav_path, dtype="float32")
    if wav.ndim > 1:
        wav = wav.mean(axis=1)
    win_samples = int(target_sec * sr)
    if len(wav) <= win_samples:
        return 0.0, len(wav) / sr

    step = int(1.0 * sr)
    best_score = -1.0
    best_start = 0
    for s in range(0, len(wav) - win_samples, step):
        seg = np.abs(wav[s : s + win_samples])
        # 以 50ms 块统计有效语音占比与能量平稳度
        block = int(0.05 * sr)
        blocks = seg[: (len(seg) // block) * block].reshape(-1, block).mean(axis=1)
        active_ratio = float(np.mean(blocks > 0.015))
        peak = float(np.max(blocks))
        if peak < 0.03 or active_ratio < 0.55 or active_ratio > 0.94:
            continue
        score = active_ratio * (1.0 - abs(active_ratio - 0.78))
        if score > best_score:
            best_score = score
            best_start = s

    return best_start / sr, target_sec
