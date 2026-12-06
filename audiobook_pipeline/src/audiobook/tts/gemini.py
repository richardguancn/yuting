from __future__ import annotations

from ..i18n import t
from .base import SynthesisResult


class GeminiTTSProvider:
    """预留的 Gemini TTS 云端适配层（需配置 GEMINI_API_KEY 方可启用）。"""

    def __init__(self, api_key: str | None = None, model_id: str = "gemini-2.5-flash-preview-tts") -> None:
        self.api_key = api_key
        self.model_id = model_id
        if not self.api_key:
            raise RuntimeError(t("gemini.missing_api_key"))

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
        raise NotImplementedError(t("gemini.not_implemented"))
