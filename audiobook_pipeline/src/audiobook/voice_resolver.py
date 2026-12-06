from __future__ import annotations

import hashlib
import json
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Literal, Optional

from .i18n import t
from .models import AuthorGender, DEFAULT_TTS_ENGINE, TTSEngine, VoiceProfile
from .preset_voices import CHILD_VOICE_REFERENCES, PRESET_VOICE_LABELS
from .public_voice import find_public_author_voice
from .tts.cosyvoice import COSYVOICE_MODEL_ID
from .tts.mlx_qwen import (
    DEFAULT_CUSTOM_VOICE_MODEL,
    DEFAULT_VOICE_CLONE_MODEL,
    normalize_qwen_language,
)

# 基于 Qwen3-TTS-12Hz-1.7B-CustomVoice 支持的中文旁白默认音色映射
DEFAULT_SPEAKER_BY_GENDER: dict[AuthorGender, str] = {
    "male": "uncle_fu",     # 沉稳温和男声
    "female": "serena",     # 温和知性女声
    "unknown": "uncle_fu",  # 未知性别默认沉稳男声
}


@dataclass
class ResolvedVoicePlan:
    mode: Literal["voice_clone", "custom_voice"]
    speaker: Optional[str]
    ref_audio: Optional[Path]
    ref_text: Optional[str]
    ref_lang: Optional[str]
    clone_strategy: Optional[Literal["xvector", "icl", "cross_lingual"]]
    target_lang: str
    voice_key: str
    voice_profile: VoiceProfile


def default_speaker_for_gender(gender: AuthorGender) -> str:
    return DEFAULT_SPEAKER_BY_GENDER.get(gender, "uncle_fu")


def _reference_decodes(path: Path) -> bool:
    cmd = [
        "ffmpeg", "-v", "error", "-xerror", "-nostdin",
        "-protocol_whitelist", "file", "-i", str(path), "-map", "0:a:0",
        "-t", "2", "-ac", "1", "-ar", "8000", "-f", "s16le", "pipe:1",
    ]
    try:
        result = subprocess.run(cmd, capture_output=True, timeout=8)
        return result.returncode == 0 and bool(result.stdout)
    except (OSError, subprocess.SubprocessError):
        return False


def _find_reference_files(
    book_dir: Path,
    ref_audio_override: Optional[Path],
    ref_text_override: Optional[Path],
    check_audio: bool,
) -> tuple[Optional[Path], Optional[Path]]:
    voice_dir = book_dir / "voice"
    candidates = [voice_dir / "author_ref.wav", voice_dir / "kato_ref.wav"]
    candidates.extend(sorted(p for p in voice_dir.glob("*.wav") if "_bak" not in p.name))
    if ref_audio_override:
        candidates = [ref_audio_override, *candidates] if check_audio else [ref_audio_override]

    wav = next(
        (path for path in dict.fromkeys(candidates) if path.is_file() and (not check_audio or _reference_decodes(path))),
        None,
    )

    if wav is None:
        return None, None

    if ref_text_override and ref_text_override.is_file() and (not ref_audio_override or wav == ref_audio_override):
        txt = ref_text_override
    else:
        cand_txt = wav.with_suffix(".txt")
        txt = cand_txt if cand_txt.exists() else None
    return wav, txt


def _with_variant_suffix(base_key: str, model_id: str, default_model_id: str, sampling_signature: Optional[str]) -> str:
    """保持默认模型与默认参数下的 cache key 不变，仅在自定义模型或采样参数时附加短哈希。"""
    sig = (sampling_signature or "").strip()
    if model_id == default_model_id and not sig:
        return base_key
    digest = hashlib.sha256(f"{model_id}|{sig}".encode("utf-8")).hexdigest()[:8]
    return f"{base_key}@{digest}"


def resolve_book_voice(
    book_dir: Path,
    author_gender: AuthorGender = "unknown",
    mode: Literal["auto", "voice_clone", "custom_voice"] = "auto",
    speaker_override: Optional[str] = None,
    ref_audio_override: Optional[Path] = None,
    ref_text_override: Optional[Path] = None,
    ref_lang: Optional[str] = None,
    target_lang: str = "chinese",
    custom_model_id: Optional[str] = None,
    clone_model_id: Optional[str] = None,
    clone_strategy_override: Optional[Literal["auto", "xvector", "icl"]] = None,
    sampling_signature: Optional[str] = None,
    public_author: Optional[str] = None,
    tts_engine: TTSEngine = DEFAULT_TTS_ENGINE,
) -> ResolvedVoicePlan:
    """根据作者原声是否存在及作者性别，解析最终使用的配音方案。"""
    scripts_meta: dict = {}
    author_script = book_dir / "scripts" / "author_intro.json"
    if author_script.exists():
        try:
            parsed = json.loads(author_script.read_text(encoding="utf-8"))
            if isinstance(parsed, dict):
                scripts_meta = parsed
        except (OSError, ValueError):
            pass

    effective_gender: AuthorGender = author_gender
    if effective_gender == "unknown" and scripts_meta.get("author_gender") in ("male", "female", "unknown"):
        effective_gender = scripts_meta["author_gender"]

    effective_ref_lang = normalize_qwen_language(ref_lang or scripts_meta.get("ref_lang") or "auto")
    effective_target_lang = normalize_qwen_language(target_lang)
    effective_clone_model = (clone_model_id or "").strip() or DEFAULT_VOICE_CLONE_MODEL
    effective_custom_model = (custom_model_id or "").strip() or DEFAULT_CUSTOM_VOICE_MODEL

    ref_wav, ref_txt_path = (None, None)
    if mode != "custom_voice":
        ref_wav, ref_txt_path = _find_reference_files(
            book_dir, ref_audio_override, ref_text_override, check_audio=mode == "auto" and public_author is not None,
        )
    if mode == "auto" and ref_audio_override is not None and ref_wav != ref_audio_override:
        print(
            t("voice.override_unreadable", name=ref_audio_override.name),
            flush=True,
        )
    if mode == "auto" and public_author is not None:
        if ref_wav:
            print(t("voice.using_local", name=ref_wav.name), flush=True)
        else:
            sources = scripts_meta.get("sources")
            ref_wav = find_public_author_voice(book_dir, public_author, sources if isinstance(sources, list) else [])
            if ref_wav is None:
                print(t("voice.fallback_preset"), flush=True)
    use_clone = False
    if mode == "voice_clone":
        if ref_wav is None:
            raise FileNotFoundError(t("voice.clone_missing_ref", voice_dir=book_dir / "voice"))
        use_clone = True
    elif mode == "auto" and ref_wav is not None:
        use_clone = True

    if use_clone and ref_wav is not None:
        try:
            ref_txt = ref_txt_path.read_text(encoding="utf-8").strip() if ref_txt_path else None
        except (OSError, UnicodeError):
            ref_txt = None
        is_cross = effective_ref_lang != "auto" and effective_ref_lang != effective_target_lang
        if clone_strategy_override == "xvector" or is_cross:
            strategy: Literal["xvector", "icl", "cross_lingual"] = "xvector"
        else:
            strategy = "icl" if ref_txt else "xvector"
        effective_ref_text = None if strategy == "xvector" else ref_txt
        rel_ref = str(ref_wav.relative_to(book_dir)) if ref_wav.is_relative_to(book_dir) else str(ref_wav)
        with ref_wav.open("rb") as reference:
            ref_digest = hashlib.file_digest(reference, "sha256").hexdigest()
        ref_text_digest = hashlib.sha256((effective_ref_text or "").encode("utf-8")).hexdigest()
        if tts_engine == "cosyvoice3-rl":
            model_id = COSYVOICE_MODEL_ID
            provider = "cosyvoice3-rl"
            if strategy == "xvector":
                strategy = "cross_lingual"
            voice_key = f"{provider}:v2:{strategy}:{ref_digest}:{effective_target_lang}:{ref_text_digest}"
        else:
            model_id = effective_clone_model
            provider = "mlx-qwen3-tts"
            base_key = f"clone_{strategy}:{ref_digest}:{effective_target_lang}:{ref_text_digest}"
            voice_key = _with_variant_suffix(base_key, model_id, DEFAULT_VOICE_CLONE_MODEL, sampling_signature)
        vp = VoiceProfile(
            provider=provider,
            model_id=model_id,
            mode="voice_clone",
            speaker=None,
            ref_audio=rel_ref,
            ref_text=effective_ref_text,
            clone_strategy=strategy,
            ref_lang=effective_ref_lang,
            language=effective_target_lang,
            sample_rate=24000,
        )
        return ResolvedVoicePlan(
            mode="voice_clone",
            speaker=None,
            ref_audio=ref_wav,
            ref_text=effective_ref_text,
            ref_lang=effective_ref_lang,
            clone_strategy=strategy,
            target_lang=effective_target_lang,
            voice_key=voice_key,
            voice_profile=vp,
        )

    # 无原作者声音时：根据作者性别自动回退默认中文音色
    chosen_speaker = (speaker_override or "").strip() or default_speaker_for_gender(effective_gender)
    if chosen_speaker.lower() in PRESET_VOICE_LABELS:
        chosen_speaker = chosen_speaker.lower()
    child_reference = CHILD_VOICE_REFERENCES.get(chosen_speaker)
    model_id = effective_clone_model if child_reference else effective_custom_model
    default_model = DEFAULT_VOICE_CLONE_MODEL if child_reference else DEFAULT_CUSTOM_VOICE_MODEL
    base_key = f"custom:{chosen_speaker}:{effective_target_lang}"
    if child_reference:
        with child_reference.open("rb") as reference:
            reference_digest = hashlib.file_digest(reference, "sha256").hexdigest()
        base_key = f"{base_key}:xvector:{reference_digest}"
    voice_key = _with_variant_suffix(base_key, model_id, default_model, sampling_signature)
    vp = VoiceProfile(
        provider="mlx-qwen3-tts",
        model_id=model_id,
        mode="custom_voice",
        speaker=chosen_speaker,
        language=effective_target_lang,
        sample_rate=24000,
    )
    return ResolvedVoicePlan(
        mode="custom_voice",
        speaker=chosen_speaker,
        ref_audio=child_reference,
        ref_text=None,
        ref_lang="chinese" if child_reference else None,
        clone_strategy="xvector" if child_reference else None,
        target_lang=effective_target_lang,
        voice_key=voice_key,
        voice_profile=vp,
    )
