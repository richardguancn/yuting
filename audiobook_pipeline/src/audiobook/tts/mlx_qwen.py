from __future__ import annotations

import gc
import random
from functools import partial
from pathlib import Path
from typing import Callable, Optional

import numpy as np

from ..i18n import t
from ..preset_voices import PRESET_VOICE_LABELS
from .base import SynthesisResult


DEFAULT_CUSTOM_VOICE_MODEL = "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16"
DEFAULT_VOICE_CLONE_MODEL = "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit"


def _trim_silence(audio: np.ndarray, sample_rate: int, threshold: float = 0.008, pad_ms: int = 35) -> np.ndarray:
    """裁剪单句首尾多余静音，保留极短自然呼吸垫片。"""
    if audio.size == 0:
        return audio
    abs_wav = np.abs(audio)
    # 以 10ms 窗平滑包络，防止瞬时噪声误触发
    win = max(1, int(sample_rate * 0.01))
    if len(abs_wav) > win:
        env = np.convolve(abs_wav, np.ones(win, dtype=np.float32) / win, mode="same")
    else:
        env = abs_wav
    active = np.where(env > threshold)[0]
    if active.size == 0:
        return audio
    pad = int(sample_rate * (pad_ms / 1000.0))
    start = max(0, int(active[0]) - pad)
    end = min(len(audio), int(active[-1]) + pad)
    return audio[start:end]


def _calc_max_tokens(text: str) -> int:
    """按 12.5 tokens/sec 计算单句最大生成 token 上限，杜绝偶发未吐 EOS 失控。"""
    max_sec = max(8.0, len(text) * 0.55 + 4.0)
    return int(max_sec * 12.5)


def _is_valid_duration(text: str, dur_sec: float) -> bool:
    """校验生成音频时长是否合理：2-4 字短标题放宽下限避免误判重算，过长截断则触发重试。"""
    min_sec = 0.12 if len(text.strip()) <= 4 else 0.25
    max_sec = max(7.0, len(text) * 0.50 + 3.0)
    return min_sec <= dur_sec < max_sec


def normalize_qwen_language(language: str) -> str:
    """将常见语言标识统一映射为 Qwen3-TTS 支持的标准小写语言名。"""
    norm = (language or "auto").strip().lower()
    mapping = {
        "zh": "chinese",
        "zh-cn": "chinese",
        "zh-hans": "chinese",
        "zh-hant": "chinese",
        "chinese": "chinese",
        "en": "english",
        "en-us": "english",
        "english": "english",
        "ja": "japanese",
        "jp": "japanese",
        "japanese": "japanese",
        "ko": "korean",
        "korean": "korean",
        "auto": "auto",
    }
    return mapping.get(norm, norm)


class _BaseQwenProvider:
    def __init__(self, model_id: str) -> None:
        import mlx.core as mx
        from mlx_audio.tts.utils import load_model

        self._mx = mx
        self.model_id = model_id
        self.model = load_model(model_id)
        self._sr = 24000

    @property
    def sample_rate(self) -> int:
        return self._sr

    def unload(self) -> None:
        del self.model
        self.model = None
        gc.collect()
        try:
            self._mx.clear_cache()
        except Exception:
            pass

    def _collect_audio(self, gen) -> SynthesisResult:
        chunks = []
        sr = self._sr
        for item in gen:
            sr = getattr(item, "sample_rate", self._sr) or self._sr
            arr = np.asarray(item.audio, dtype=np.float32).reshape(-1)
            if arr.size > 0:
                chunks.append(arr)
        self._sr = sr
        if not chunks:
            return SynthesisResult(audio=np.zeros(0, dtype=np.float32), sample_rate=sr)
        merged = np.concatenate(chunks)
        return SynthesisResult(audio=_trim_silence(merged, sr), sample_rate=sr)

    def _synthesize_with_guard(self, text: str, fn) -> SynthesisResult:
        # 复读/漏字保护：异常过短或触及 max_tokens 截断时更换随机种子重试（最多 2 次）
        best: Optional[SynthesisResult] = None
        for attempt in range(2):
            seed = 42 + attempt * 101
            self._mx.random.seed(seed)
            random.seed(seed)
            res = fn(seed)
            dur = len(res.audio) / max(1, res.sample_rate)
            best = res
            if _is_valid_duration(text, dur):
                return res
        assert best is not None
        return best


class QwenCustomVoiceProvider(_BaseQwenProvider):
    """基于 Qwen3-TTS CustomVoice 的中文高品质合成（支持逐句动态 instruct 与 Continuous Batching）。"""

    def __init__(
        self,
        model_id: str = DEFAULT_CUSTOM_VOICE_MODEL,
        speaker: str = "uncle_fu",
        temperature: float = 0.65,
        top_p: float = 0.9,
        repetition_penalty: float = 1.05,
    ) -> None:
        super().__init__(model_id)
        supported = []
        if hasattr(self.model, "get_supported_speakers"):
            supported = self.model.get_supported_speakers()
        self.supported_speakers = supported
        if speaker in PRESET_VOICE_LABELS and supported and speaker not in supported:
            self.unload()
            raise ValueError(t("qwen.unsupported_speaker", label=t(f"speaker.{speaker}")))
        self.speaker = speaker if (not supported or speaker in supported) else supported[0]
        self.temperature = temperature
        self.top_p = top_p
        self.repetition_penalty = repetition_penalty

    def synthesize(
        self,
        text: str,
        *,
        instruct: str = "",
        language: str = "chinese",
        seed: int = 42,
    ) -> SynthesisResult:
        max_tokens = _calc_max_tokens(text)
        qwen_lang = normalize_qwen_language(language)

        def _run(s: int) -> SynthesisResult:
            gen = self.model.generate_custom_voice(
                text=text,
                speaker=self.speaker,
                language=qwen_lang,
                instruct=instruct or None,
                max_tokens=max_tokens,
                temperature=self.temperature,
                top_p=self.top_p,
                repetition_penalty=self.repetition_penalty,
            )
            return self._collect_audio(gen)

        return self._synthesize_with_guard(text, _run)

    def synthesize_batch(
        self,
        items: list[tuple[int, str, str]],
        *,
        language: str = "chinese",
        batch_size: int = 4,
        on_item_done: Optional[Callable[[int, SynthesisResult], None]] = None,
    ) -> dict[int, SynthesisResult]:
        """按句长分桶执行 Continuous Batching 并发合成，异常单句自动回退单句重试。"""
        results: dict[int, SynthesisResult] = {}
        if not items:
            return results

        if batch_size <= 1 or len(items) <= 1 or not hasattr(self.model, "create_tts_batch_session"):
            for seq_idx, text, instruct in items:
                res = self.synthesize(text, instruct=instruct, language=language)
                results[seq_idx] = res
                if on_item_done:
                    on_item_done(seq_idx, res)
            return results

        from mlx_audio.tts.continuous import TTSBatchItem, TTSBatchOptions

        qwen_lang = normalize_qwen_language(language)
        is_small_0b6 = getattr(getattr(self.model, "config", None), "tts_model_size", "") == "0b6"

        # 按字数升序排布再切分相近长度桶，显著减少 padding 浪费
        sorted_items = sorted(items, key=lambda x: len(x[1]))
        bucket_cap = max(batch_size * 4, 16)
        item_map = {seq_idx: (text, instruct) for seq_idx, text, instruct in items}

        for start in range(0, len(sorted_items), bucket_cap):
            bucket = sorted_items[start : start + bucket_cap]
            bucket_max_tokens = max(_calc_max_tokens(t) for _, t, _ in bucket)
            self._mx.random.seed(42)
            random.seed(42)

            options = TTSBatchOptions(
                temperature=self.temperature,
                top_p=self.top_p,
                top_k=50,
                repetition_penalty=self.repetition_penalty,
                max_tokens=bucket_max_tokens,
                lang_code=qwen_lang,
                stream=False,
                max_batch_size=min(batch_size, len(bucket)),
                verbose=False,
            )

            retry_ids: list[int] = []
            try:
                session = self.model.create_tts_batch_session(options)
                session.add(
                    [
                        TTSBatchItem(
                            sequence_id=seq_idx,
                            text=text,
                            voice=self.speaker,
                            instruct=None if is_small_0b6 else (instruct or None),
                        )
                        for seq_idx, text, instruct in bucket
                    ]
                )

                seen_ids: set[int] = set()
                while not session.idle:
                    for event in session.step():
                        if event.error is not None:
                            raise event.error
                        seq_idx = event.sequence_id
                        if event.audio is None or event.samples <= 0:
                            continue
                        sr = event.sample_rate or self._sr
                        self._sr = sr
                        arr = np.asarray(event.audio, dtype=np.float32).reshape(-1)
                        trimmed = _trim_silence(arr, sr)
                        res = SynthesisResult(audio=trimmed, sample_rate=sr)
                        text, _ = item_map[seq_idx]
                        dur = len(trimmed) / max(1, sr)
                        seen_ids.add(seq_idx)
                        if _is_valid_duration(text, dur):
                            results[seq_idx] = res
                            if on_item_done:
                                on_item_done(seq_idx, res)
                        else:
                            retry_ids.append(seq_idx)

                for seq_idx, _, _ in bucket:
                    if seq_idx not in seen_ids and seq_idx not in retry_ids:
                        retry_ids.append(seq_idx)
            except Exception:
                retry_ids = [seq_idx for seq_idx, _, _ in bucket if seq_idx not in results]

            for seq_idx in retry_ids:
                text, instruct = item_map[seq_idx]
                res = self.synthesize(text, instruct=instruct, language=language)
                results[seq_idx] = res
                if on_item_done:
                    on_item_done(seq_idx, res)

        return results


class QwenVoiceCloneProvider(_BaseQwenProvider):
    """基于 Qwen3-TTS Base 的零样本声音克隆（带声纹缓存与批量支持）。

    跨语种（如日语原声 -> 中文播报）默认走纯声纹 x-vector 模式（ref_text=None），
    避免参考原文的语种上下文把目标中文读出外语腔调。
    """

    def __init__(
        self,
        ref_audio: Path,
        ref_text: Optional[str] = None,
        ref_lang: str = "auto",
        target_lang: str = "chinese",
        use_xvector_only: Optional[bool] = None,
        model_id: str = DEFAULT_VOICE_CLONE_MODEL,
        temperature: float = 0.65,
        top_p: float = 0.9,
        repetition_penalty: float = 1.05,
    ) -> None:
        super().__init__(model_id)
        from mlx_audio.utils import load_audio

        self.ref_audio = str(ref_audio)
        self.ref_audio_arr = load_audio(self.ref_audio, sample_rate=self._sr)
        self.ref_lang = normalize_qwen_language(ref_lang)
        self.target_lang = normalize_qwen_language(target_lang)
        self.temperature = temperature
        self.top_p = top_p
        self.repetition_penalty = repetition_penalty
        cleaned_ref_text = (ref_text or "").strip()

        if use_xvector_only is None:
            cross_lingual = self.ref_lang != "auto" and self.ref_lang != self.target_lang
            self.use_xvector_only = cross_lingual or not cleaned_ref_text
        else:
            self.use_xvector_only = use_xvector_only

        self.clone_strategy = "xvector" if self.use_xvector_only else "icl"
        self.ref_text = None if self.use_xvector_only else cleaned_ref_text

        # 预提取并缓存参考音频的 speaker_embedding，避免几千句话重复计算 mel + speaker_encoder
        if getattr(self.model, "speaker_encoder", None) is not None and hasattr(self.model, "extract_speaker_embedding"):
            cached_embed = self.model.extract_speaker_embedding(self.ref_audio_arr, sr=self._sr)
            orig_extract = self.model.extract_speaker_embedding
            ref_len = len(self.ref_audio_arr)
            ref_obj = self.ref_audio_arr

            def _cached_extract(audio, sr: int = 24000):
                if audio is ref_obj or (hasattr(audio, "shape") and len(audio.shape) == 1 and audio.shape[0] == ref_len and sr == self._sr):
                    return cached_embed
                return orig_extract(audio, sr=sr)

            self.model.extract_speaker_embedding = _cached_extract

    def synthesize(
        self,
        text: str,
        *,
        instruct: str = "",
        language: str = "chinese",
        seed: int = 42,
    ) -> SynthesisResult:
        qwen_lang = normalize_qwen_language(language)
        kwargs: dict = {
            "text": text,
            "ref_audio": self.ref_audio_arr,
            "ref_text": self.ref_text,
            "lang_code": qwen_lang,
            "max_tokens": _calc_max_tokens(text),
            "temperature": self.temperature,
            "top_p": self.top_p,
            "repetition_penalty": self.repetition_penalty,
        }

        def _run(s: int) -> SynthesisResult:
            gen = self.model.generate(**kwargs)
            return self._collect_audio(gen)

        return self._synthesize_with_guard(text, _run)

    def synthesize_batch(
        self,
        items: list[tuple[int, str, str]],
        *,
        language: str = "chinese",
        batch_size: int = 4,
        on_item_done: Optional[Callable[[int, SynthesisResult], None]] = None,
    ) -> dict[int, SynthesisResult]:
        """同一作者的多句共用参考声音，并行合成后按句返回。"""
        results: dict[int, SynthesisResult] = {}
        can_batch = callable(getattr(self.model, "batch_generate", None))
        if self.use_xvector_only:
            can_batch = (
                can_batch
                and callable(getattr(self.model, "_prepare_generation_inputs", None))
                and getattr(self.model, "speaker_encoder", None) is not None
            )
        else:
            can_batch = can_batch and bool(self.ref_text)
        if batch_size <= 1 or len(items) <= 1 or not can_batch:
            if batch_size > 1 and len(items) > 1:
                print(t("qwen.batch_unsupported"), flush=True)
            for seq_idx, text, instruct in items:
                res = self.synthesize(text, instruct=instruct, language=language)
                results[seq_idx] = res
                if on_item_done:
                    on_item_done(seq_idx, res)
            return results

        qwen_lang = normalize_qwen_language(language)
        sorted_items = sorted(items, key=lambda x: len(x[1]))
        print(t("qwen.batch_start", count=min(batch_size, len(items))), flush=True)

        for start in range(0, len(sorted_items), batch_size):
            chunk = sorted_items[start : start + batch_size]
            max_tok = max(_calc_max_tokens(t) for _, t, _ in chunk)
            self._mx.random.seed(42)
            random.seed(42)
            gen = self._generate_voice_batch(
                texts=[t for _, t, _ in chunk],
                lang_code=qwen_lang,
                max_tokens=max_tok,
                temperature=self.temperature,
                top_p=self.top_p,
                repetition_penalty=self.repetition_penalty,
            )
            try:
                for br in gen:
                    local_idx = br.sequence_idx
                    seq_idx, text, _ = chunk[local_idx]
                    sr = br.sample_rate or self._sr
                    self._sr = sr
                    arr = np.asarray(br.audio, dtype=np.float32).reshape(-1)
                    trimmed = _trim_silence(arr, sr)
                    if br.token_count < max_tok and _is_valid_duration(text, len(trimmed) / max(1, sr)):
                        results[seq_idx] = SynthesisResult(audio=trimmed, sample_rate=sr)
            except Exception as exc:
                print(t("qwen.batch_retry", exc=exc), flush=True)
            finally:
                gen.close()

            for seq_idx, text, instruct in chunk:
                if seq_idx not in results:
                    results[seq_idx] = self.synthesize(text, instruct=instruct, language=language)
                if on_item_done:
                    on_item_done(seq_idx, results[seq_idx])

        return results

    def _generate_voice_batch(self, **kwargs):
        if not self.use_xvector_only:
            yield from self.model.batch_generate(ref_audio=self.ref_audio_arr, ref_text=self.ref_text, **kwargs)
            return

        # MLX 的批量入口仅接受成对的参考音频和文本。纯声纹模式在每句准备时注入原声，
        # 因此可以复用原有的批量解码，也不会把外语参考文本送入模型。
        prepare = self.model._prepare_generation_inputs
        self.model._prepare_generation_inputs = partial(prepare, ref_audio=self.ref_audio_arr)
        try:
            yield from self.model.batch_generate(**kwargs)
        finally:
            self.model._prepare_generation_inputs = prepare
