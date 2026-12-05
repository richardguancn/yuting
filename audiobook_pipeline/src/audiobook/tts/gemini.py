from __future__ import annotations

from .base import SynthesisResult


class GeminiTTSProvider:
    """预留的 Gemini TTS 云端适配层（需配置 GEMINI_API_KEY 方可启用）。"""

    def __init__(self, api_key: str | None = None, model_id: str = "gemini-2.5-flash-preview-tts") -> None:
        self.api_key = api_key
        self.model_id = model_id
        if not self.api_key:
            raise RuntimeError(
                "GeminiTTSProvider 需要提供 GEMINI_API_KEY；鱼听默认使用本地语音合成。"
            )

    @property
    def sample_rate(self) -> int:
        return 24000

    def synthesize(
        self,
        text: str,
        *,
        instruct: str = "",
        language: str = "Chinese",
        seed: int = 42,
    ) -> SynthesisResult:
        raise NotImplementedError("预留接口：配置 GEMINI_API_KEY 后可接入 google-genai SDK 实现。")
