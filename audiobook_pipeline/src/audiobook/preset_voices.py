from pathlib import Path


PRESET_VOICE_LABELS = {
    "uncle_fu": "沉稳学者男声",
    "serena": "温和知性女声",
    "vivian": "清亮女声",
    "dylan": "北京青年男声",
    "eric": "四川青年男声",
    "ryan": "英文男声",
    "aiden": "英文青年男声",
    "ono_anna": "日语轻快女声",
    "sohee": "韩语温柔女声",
    "child_boy": "自然男童",
    "child_girl": "清亮女童",
    "child_playful": "活泼童声",
}

# 由 Qwen3-TTS VoiceDesign 合成的普通话故事片段，用于固定童声的音色。
CHILD_VOICE_REFERENCES = {
    voice: Path(__file__).with_name("voice_assets") / f"{voice}.wav"
    for voice in ("child_boy", "child_girl", "child_playful")
}
