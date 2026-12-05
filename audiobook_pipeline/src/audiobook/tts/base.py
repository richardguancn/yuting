from __future__ import annotations

from dataclasses import dataclass
from typing import Protocol

import numpy as np


@dataclass
class SynthesisResult:
    audio: np.ndarray
    sample_rate: int


class TTSProvider(Protocol):
    @property
    def sample_rate(self) -> int: ...

    def synthesize(
        self,
        text: str,
        *,
        instruct: str = "",
        language: str = "Chinese",
        seed: int = 42,
    ) -> SynthesisResult: ...
