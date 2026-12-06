from __future__ import annotations

import hashlib
import json
import os
import subprocess
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path
from typing import Callable, Optional

import numpy as np
import soundfile as sf

from .i18n import t
from .text_normalizer import has_readable_text
from .tts.base import TTSProvider


@contextmanager
def _staged_output(destination: Path):
    with tempfile.NamedTemporaryFile(dir=destination.parent, suffix=destination.suffix, delete=False) as file:
        staged = Path(file.name)
    try:
        yield staged
        os.replace(staged, destination)
    finally:
        staged.unlink(missing_ok=True)


def write_json_atomically(destination: Path, payload: dict) -> None:
    with _staged_output(destination) as staged:
        staged.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")


def _fade_edges(audio: np.ndarray, sample_rate: int, fade_ms: int = 12) -> np.ndarray:
    """对句首尾做极短淡入淡出，消除拼接爆音。"""
    n = len(audio)
    fade = min(n // 2, int(sample_rate * fade_ms / 1000.0))
    if fade <= 1:
        return audio
    out = audio.copy()
    ramp = np.linspace(0.0, 1.0, fade, dtype=np.float32)
    out[:fade] *= ramp
    out[-fade:] *= ramp[::-1]
    return out


def _sentence_cache_path(
    cache_dir: Path,
    chapter_id: str,
    sentence_id: str,
    spoken_text: str,
    instruct: str,
    voice_key: str,
) -> Path:
    digest = hashlib.sha256(
        f"{voice_key}|{spoken_text}|{instruct}".encode("utf-8")
    ).hexdigest()[:12]
    return cache_dir / chapter_id / f"{sentence_id}_{digest}.wav"


def encode_m4a_loudnorm(wav_path: Path, m4a_path: Path) -> None:
    """广播级响度归一化（-16 LUFS）并导出适合 iOS AVPlayer 流式跳转的 AAC M4A。"""
    m4a_path.parent.mkdir(parents=True, exist_ok=True)
    with _staged_output(m4a_path) as staged:
        cmd = [
            "ffmpeg",
            "-y",
            "-i",
            str(wav_path),
            "-af",
            "loudnorm=I=-16:TP=-1.5:LRA=11",
            "-c:a",
            "aac",
            "-b:a",
            "96k",
            "-ar",
            "24000",
            "-ac",
            "1",
            "-movflags",
            "+faststart",
            str(staged),
        ]
        subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def synthesize_alignment_chapter(
    book_dir: Path,
    chapter_id: str,
    provider: TTSProvider | Callable[[], TTSProvider],
    voice_key: str,
    language: str = "Chinese",
    progress_cb: Optional[Callable[[int, int, str], None]] = None,
    batch_size: int = 4,
    live_playback_dir: Path | None = None,
    output_chapter: dict | None = None,
) -> tuple[int, float]:
    """批量/逐句合成并按原句顺序拼接整章，返回 (chapter_duration_ms, real_time_factor)。"""
    from .pipeline import prepare_existing_reading_alignment, probe_audio_duration_ms

    align_path = book_dir / "alignments" / f"{chapter_id}.json"
    align = prepare_existing_reading_alignment(book_dir, json.loads(align_path.read_text(encoding="utf-8")))
    if output_chapter is not None:
        align_path = book_dir / output_chapter["alignment_file"]
        align_path.parent.mkdir(parents=True, exist_ok=True)
        align["audio_file"] = output_chapter["audio_file"]

    sentences_flat = []
    skipped = 0
    for paragraph in align.get("paragraphs", []):
        sentences = paragraph.get("sentences", [])
        readable = [sentence for sentence in sentences if has_readable_text(sentence["spoken_text"])]
        if len(readable) != len(sentences):
            skipped += len(sentences) - len(readable)
            paragraph["sentences"] = readable
        sentences_flat.extend(readable)
    if skipped:
        print(t("packager.skipped_fragments", chapter_id=chapter_id, skipped=skipped), flush=True)
    if not sentences_flat:
        return 0, 0.0

    cache_dir = book_dir / ".cache_wav"
    (cache_dir / chapter_id).mkdir(parents=True, exist_ok=True)

    total = len(sentences_flat)
    cache_paths: list[Path] = []
    pending_items: list[tuple[int, str, str]] = []
    completed_count = 0

    for idx, s in enumerate(sentences_flat):
        sid = s["id"]
        spoken = s["spoken_text"]
        instruct = s["prosody"].get("instruct", "")
        c_path = _sentence_cache_path(cache_dir, chapter_id, sid, spoken, instruct, voice_key)
        cache_paths.append(c_path)
        try:
            cached = sf.info(c_path).frames > 0 if c_path.is_file() else False
        except (OSError, RuntimeError):
            cached = False
        if cached:
            completed_count += 1
        else:
            c_path.unlink(missing_ok=True)
            pending_items.append((idx, spoken, instruct))

    if live_playback_dir is not None:
        live_playback_dir.mkdir(parents=True, exist_ok=True)
        clips = [
            {
                "file": path.name,
                "beforeMs": int(sentence["prosody"].get("pause_before_ms", 0)),
                "afterMs": int(sentence["prosody"].get("pause_after_ms", 320)),
            }
            for path, sentence in zip(cache_paths, sentences_flat, strict=True)
        ]
        with _staged_output(live_playback_dir / f"{chapter_id}.json") as staged:
            staged.write_text(json.dumps(clips, ensure_ascii=False), encoding="utf-8")

    if completed_count > 0 and progress_cb:
        progress_cb(completed_count, total, t("packager.resumed_progress", completed=completed_count, total=total))

    infer_seconds = 0.0
    if pending_items:
        active_provider = provider() if callable(provider) else provider

        def _on_item_done(seq_idx: int, res) -> None:
            nonlocal completed_count
            if not res.audio.size or not np.isfinite(res.audio).all():
                raise ValueError(t("packager.empty_audio"))
            wav = _fade_edges(res.audio, res.sample_rate)
            with _staged_output(cache_paths[seq_idx]) as staged:
                sf.write(staged, wav, res.sample_rate)
            completed_count += 1
            if progress_cb:
                preview = " ".join(sentences_flat[seq_idx]["display_text"].splitlines())
                progress_cb(completed_count, total, t("packager.sentence_preview", index=seq_idx + 1, preview=preview))

        t0 = time.monotonic()
        if live_playback_dir is not None and batch_size > 1 and pending_items[0][0] == 0:
            idx, spoken, instruct = pending_items.pop(0)
            _on_item_done(idx, active_provider.synthesize(spoken, instruct=instruct, language=language))
        if batch_size > 1 and len(pending_items) > 1 and hasattr(active_provider, "synthesize_batch"):
            active_provider.synthesize_batch(
                pending_items,
                language=language,
                batch_size=batch_size,
                on_item_done=_on_item_done,
            )
        else:
            for seq_idx, spoken, instruct in pending_items:
                res = active_provider.synthesize(spoken, instruct=instruct, language=language)
                _on_item_done(seq_idx, res)
        infer_seconds += time.monotonic() - t0

    sr = sf.info(cache_paths[0]).samplerate
    cursor_samples = 0

    raw_wav_path = cache_dir / f"{chapter_id}_full.wav"
    with _staged_output(raw_wav_path) as staged:
        with sf.SoundFile(staged, "w", samplerate=sr, channels=1) as chapter:
            for path, sentence in zip(cache_paths, sentences_flat, strict=True):
                prosody = sentence["prosody"]
                wav, file_sr = sf.read(path, dtype="float32")
                if file_sr != sr:
                    raise ValueError(t("packager.sample_rate_mismatch", name=path.name))
                before = max(0, round(sr * int(prosody.get("pause_before_ms", 0)) / 1000))
                after = max(0, round(sr * int(prosody.get("pause_after_ms", 320)) / 1000))
                chapter.write(np.zeros(before, dtype=np.float32))
                cursor_samples += before
                sentence["start_ms"] = round(cursor_samples * 1000 / sr)
                chapter.write(wav)
                cursor_samples += len(wav)
                sentence["end_ms"] = round(cursor_samples * 1000 / sr)
                chapter.write(np.zeros(after, dtype=np.float32))
                cursor_samples += after
    duration_ms = round(cursor_samples * 1000 / sr)

    m4a_path = book_dir / align["audio_file"]
    encode_m4a_loudnorm(raw_wav_path, m4a_path)

    # 更新章节真实时长并保存对齐 JSON
    real_ms = probe_audio_duration_ms(m4a_path)
    align["duration_ms"] = real_ms
    write_json_atomically(align_path, align)

    # 同步回写 book.json
    manifest_path = book_dir / "book.json"
    if output_chapter is not None:
        output_chapter["duration_ms"] = real_ms
        output_chapter["sentence_count"] = total
        output_chapter["char_count"] = sum(len(p["display_text"]) for p in align["paragraphs"])
    elif manifest_path.exists():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for ch in manifest.get("chapters", []):
            if ch["id"] == chapter_id:
                ch["duration_ms"] = real_ms
                ch["sentence_count"] = total
                ch["char_count"] = sum(len(p["display_text"]) for p in align["paragraphs"])
                break
        write_json_atomically(manifest_path, manifest)

    audio_sec = max(0.001, duration_ms / 1000.0)
    rtf = infer_seconds / audio_sec
    return real_ms, rtf
