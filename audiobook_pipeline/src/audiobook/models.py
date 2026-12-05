from __future__ import annotations

from dataclasses import asdict, dataclass, field
from typing import Literal, Optional


ParagraphKind = Literal["heading", "subheading", "body", "quote"]
ProsodyLabel = Literal[
    "heading",
    "subheading",
    "dialogue",
    "question",
    "exclamation",
    "reflection",
    "narration",
]
ChapterKind = Literal["author_intro", "overview", "preface", "chapter", "epilogue"]


@dataclass
class ProsodyConfig:
    label: ProsodyLabel
    pause_before_ms: int = 0
    pause_after_ms: int = 320
    instruct: str = "温和沉稳的学者讲述口吻，吐字清晰，自然流畅"


@dataclass
class SentenceItem:
    id: str
    display_text: str
    spoken_text: str
    prosody: ProsodyConfig
    char_start: int
    char_end: int
    start_ms: int = 0
    end_ms: int = 0

    def to_dict(self) -> dict:
        return {
            "id": self.id,
            "display_text": self.display_text,
            "spoken_text": self.spoken_text,
            "prosody": asdict(self.prosody),
            "start_ms": self.start_ms,
            "end_ms": self.end_ms,
            "char_start": self.char_start,
            "char_end": self.char_end,
        }


@dataclass
class ParagraphItem:
    id: str
    kind: ParagraphKind
    display_text: str
    sentences: list[SentenceItem] = field(default_factory=list)
    image_file: Optional[str] = None
    image_alt: Optional[str] = None
    pdf_page: Optional[int] = None

    def to_dict(self) -> dict:
        result = {
            "id": self.id,
            "kind": self.kind,
            "display_text": self.display_text,
            "sentences": [s.to_dict() for s in self.sentences],
        }
        if self.image_file:
            result["image_file"] = self.image_file
            result["image_alt"] = self.image_alt or ""
        if self.pdf_page is not None:
            result["pdf_page"] = self.pdf_page
        return result


@dataclass
class ChapterAlignment:
    chapter_id: str
    title: str
    kind: ChapterKind
    audio_file: str
    duration_ms: int
    paragraphs: list[ParagraphItem] = field(default_factory=list)
    reading_text_version: int = 0

    def to_dict(self) -> dict:
        return {
            "chapter_id": self.chapter_id,
            "title": self.title,
            "kind": self.kind,
            "audio_file": self.audio_file,
            "duration_ms": self.duration_ms,
            "paragraphs": [p.to_dict() for p in self.paragraphs],
            "reading_text_version": self.reading_text_version,
        }


@dataclass
class ChapterMeta:
    id: str
    index: int
    title: str
    kind: ChapterKind
    audio_file: str
    alignment_file: str
    duration_ms: int = 0
    char_count: int = 0
    sentence_count: int = 0

    def to_dict(self) -> dict:
        return asdict(self)


AuthorGender = Literal["male", "female", "unknown"]
TTSEngine = Literal["cosyvoice3-rl", "qwen"]
DEFAULT_TTS_ENGINE: TTSEngine = "cosyvoice3-rl"


@dataclass
class VoiceProfile:
    provider: str
    model_id: str
    mode: Literal["custom_voice", "voice_clone"]
    speaker: Optional[str] = None
    ref_audio: Optional[str] = None
    ref_text: Optional[str] = None
    clone_strategy: Optional[Literal["xvector", "icl", "cross_lingual"]] = None
    ref_lang: Optional[str] = None
    language: str = "chinese"
    sample_rate: int = 24000

    def to_dict(self) -> dict:
        return asdict(self)


@dataclass
class BookManifest:
    book_id: str
    title: str
    author: str
    language: str
    source_file: str
    cover_image: Optional[str]
    voice_profile: VoiceProfile
    author_gender: AuthorGender = "unknown"
    chapters: list[ChapterMeta] = field(default_factory=list)

    def to_dict(self) -> dict:
        return {
            "book_id": self.book_id,
            "title": self.title,
            "author": self.author,
            "author_gender": self.author_gender,
            "language": self.language,
            "source_file": self.source_file,
            "cover_image": self.cover_image,
            "voice_profile": self.voice_profile.to_dict(),
            "chapters": [c.to_dict() for c in self.chapters],
        }


@dataclass
class ParsedParagraph:
    kind: ParagraphKind
    text: str
    source_id: Optional[str] = None
    read_aloud: bool = True
    image_file: Optional[str] = None
    image_alt: Optional[str] = None
    pdf_page: Optional[int] = None


@dataclass
class ParsedChapter:
    id: str
    index: int
    title: str
    kind: ChapterKind
    paragraphs: list[ParsedParagraph]
