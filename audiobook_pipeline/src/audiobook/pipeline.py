from __future__ import annotations

import json
import re
import subprocess
from collections import defaultdict
from dataclasses import replace
from pathlib import Path
from typing import Optional

from .audio_packager import write_json_atomically
from .epub_parser import parse_epub
from .i18n import t
from .pdf_parser import parse_pdf
from .intro_builder import load_intro_chapters
from .polyphone import audit_book_polyphones
from .models import (
    AuthorGender,
    BookManifest,
    ChapterAlignment,
    ChapterMeta,
    DEFAULT_TTS_ENGINE,
    ParagraphItem,
    ParsedChapter,
    ParsedParagraph,
    SentenceItem,
    TTSEngine,
    VoiceProfile,
)
from .reading_text import READING_TEXT_VERSION, prepare_reading_paragraphs
from .text_normalizer import (
    classify_prosody,
    has_readable_text,
    load_pronunciation_overrides,
    normalize_for_tts,
    split_sentences_with_offsets,
)
from .voice_resolver import resolve_book_voice


def _compile_reading_paragraphs(
    source_paragraphs: list[ParsedParagraph],
    overrides: dict[str, str],
    previous: list[dict],
) -> list[ParagraphItem]:
    paragraphs_out: list[ParagraphItem] = []
    first_heading_seen = False
    old_by_id = {p["id"]: p.get("sentences", []) for p in previous}
    indexed = []
    text_index = image_index = caption_index = 0
    for p in source_paragraphs:
        if p.image_file:
            image_index += 1
            identifier = f"image{image_index:04d}"
        elif not p.read_aloud:
            caption_index += 1
            identifier = f"caption{caption_index:04d}"
        else:
            text_index += 1
            identifier = f"p{text_index:04d}"
        indexed.append(replace(p, source_id=p.source_id or identifier))
    for p in prepare_reading_paragraphs(indexed):
        p_id = p.source_id
        assert p_id is not None
        spoken_items = []
        if p.read_aloud and not p.image_file:
            for display, start, end in split_sentences_with_offsets(p.text):
                spoken = normalize_for_tts(display, overrides=overrides)
                if has_readable_text(spoken):
                    spoken_items.append((display, spoken, start, end))
        sent_items: list[SentenceItem] = []
        old_sentences = old_by_id.get(p_id, [])
        reserved = {s["id"] for s in old_sentences}
        by_content: dict[tuple[str, str, str], list[dict]] = defaultdict(list)
        for sentence in reversed(old_sentences):
            by_content[(sentence["display_text"], sentence["spoken_text"],
                        sentence.get("prosody", {}).get("instruct", ""))].append(sentence)
        next_id = 1

        for s_idx, (s_disp, spoken, c_start, c_end) in enumerate(spoken_items):
            is_first_h = p.kind == "heading" and not first_heading_seen
            if p.kind == "heading":
                first_heading_seen = True
            prosody = classify_prosody(
                sentence_text=s_disp,
                paragraph_kind=p.kind,
                is_last_in_paragraph=(s_idx == len(spoken_items) - 1),
                is_first_heading=is_first_h,
            )
            matches = by_content[(s_disp, spoken, prosody.instruct)]
            old = matches.pop() if matches else None
            if old:
                sentence_id = old["id"]
            else:
                while f"{p_id}_s{next_id:03d}" in reserved:
                    next_id += 1
                sentence_id = f"{p_id}_s{next_id:03d}"
                next_id += 1
            sent_items.append(
                SentenceItem(
                    id=sentence_id,
                    display_text=s_disp,
                    spoken_text=spoken,
                    prosody=prosody,
                    char_start=c_start,
                    char_end=c_end,
                    start_ms=old.get("start_ms", 0) if old else 0,
                    end_ms=old.get("end_ms", 0) if old else 0,
                )
            )

        paragraphs_out.append(
            ParagraphItem(
                id=p_id,
                kind=p.kind,
                display_text=p.text,
                sentences=sent_items,
                image_file=p.image_file,
                image_alt=p.image_alt,
                pdf_page=p.pdf_page,
            )
        )
    return paragraphs_out


def prepare_existing_reading_alignment(book_dir: Path, alignment: dict) -> dict:
    if alignment.get("reading_text_version", 0) >= READING_TEXT_VERSION:
        return alignment
    previous = alignment.get("paragraphs", [])
    source = [ParsedParagraph(p["kind"], p["display_text"], p["id"],
                              image_file=p.get("image_file"), image_alt=p.get("image_alt"),
                              pdf_page=p.get("pdf_page")) for p in previous]
    overrides = load_pronunciation_overrides(book_dir / "scripts" / "pronunciation_overrides.json")
    paragraphs = _compile_reading_paragraphs(source, overrides, previous)
    return {
        **alignment,
        "paragraphs": [paragraph.to_dict() for paragraph in paragraphs],
        "reading_text_version": READING_TEXT_VERSION,
    }


def _compile_parsed_chapter(
    ch: ParsedChapter,
    book_dir: Path,
    overrides: dict[str, str],
) -> ChapterMeta:
    """切分朗读文字并尽可能复用未改动句子的音频。"""
    (book_dir / "alignments").mkdir(parents=True, exist_ok=True)

    audio_rel = f"chapters/{ch.id}.m4a"
    align_rel = f"alignments/{ch.id}.json"

    align_path = book_dir / align_rel
    old: dict = {}
    if align_path.exists():
        try:
            old = json.loads(align_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            pass
    previous = old.get("paragraphs", [])
    paragraphs_out = _compile_reading_paragraphs(ch.paragraphs, overrides, previous)
    new_sentences = [sentence.to_dict() for p in paragraphs_out for sentence in p.sentences]
    old_sentences = [sentence for p in previous for sentence in p.get("sentences", [])]
    existing_duration = int(old.get("duration_ms", 0)) if new_sentences and new_sentences == old_sentences else 0

    align_obj = ChapterAlignment(
        chapter_id=ch.id,
        title=ch.title,
        kind=ch.kind,
        audio_file=audio_rel,
        duration_ms=existing_duration,
        paragraphs=paragraphs_out,
        reading_text_version=READING_TEXT_VERSION,
    )
    write_json_atomically(align_path, align_obj.to_dict())

    return ChapterMeta(
        id=ch.id,
        index=ch.index,
        title=ch.title,
        kind=ch.kind,
        audio_file=audio_rel,
        alignment_file=align_rel,
        duration_ms=existing_duration,
        char_count=sum(len(para.display_text) for para in paragraphs_out),
        sentence_count=len(new_sentences),
    )


def parse_book_to_alignments(
    epub_path: Path,
    book_dir: Path,
    voice_profile: Optional[VoiceProfile] = None,
    author_gender: AuthorGender = "unknown",
    ref_lang: Optional[str] = None,
    custom_model_id: Optional[str] = None,
    clone_model_id: Optional[str] = None,
    clone_strategy: Optional[str] = None,
    target_lang: str = "chinese",
    tts_engine: TTSEngine = DEFAULT_TTS_ENGINE,
    native_helper: Optional[Path] = None,
) -> BookManifest:
    """解析电子书并合并导读脚本，生成阅读内容和逐句对齐数据。"""
    book_dir.mkdir(parents=True, exist_ok=True)
    alignments_dir = book_dir / "alignments"
    alignments_dir.mkdir(parents=True, exist_ok=True)
    scripts_dir = book_dir / "scripts"
    overrides = load_pronunciation_overrides(scripts_dir / "pronunciation_overrides.json")

    if epub_path.suffix.lower() == ".pdf":
        title, author, cover_filename, chapters = parse_pdf(epub_path, book_dir, native_helper)
    elif epub_path.suffix.lower() == ".epub":
        title, author, cover_filename, chapters = parse_epub(epub_path, book_dir / "cover.jpeg", book_dir, native_helper)
    else:
        raise ValueError(t("pipeline.invalid_source_type"))
    if not chapters:
        raise ValueError(t("pipeline.no_content_found"))
    intro_chapters = load_intro_chapters(scripts_dir)

    all_parsed: list[ParsedChapter] = []
    for ch in intro_chapters:
        all_parsed.append(ch)
    for ch in chapters:
        ch.index = len(all_parsed)
        all_parsed.append(ch)

    effective_gender = author_gender
    author_script = scripts_dir / "author_intro.json"
    if effective_gender == "unknown" and author_script.exists():
        try:
            meta = json.loads(author_script.read_text(encoding="utf-8"))
            if meta.get("author_gender") in ("male", "female", "unknown"):
                effective_gender = meta["author_gender"]
        except Exception:
            pass

    if voice_profile is None:
        strategy_override = clone_strategy if clone_strategy in ("auto", "xvector", "icl") else None
        voice_profile = resolve_book_voice(
            book_dir=book_dir,
            author_gender=effective_gender,
            mode="auto",
            ref_lang=ref_lang,
            target_lang=target_lang,
            custom_model_id=custom_model_id,
            clone_model_id=clone_model_id,
            clone_strategy_override=strategy_override,
            tts_engine=tts_engine,
        ).voice_profile

    chapter_metas = [_compile_parsed_chapter(ch, book_dir, overrides) for ch in all_parsed]

    manifest = BookManifest(
        book_id=book_dir.name,
        title=title,
        author=author,
        author_gender=effective_gender,
        language="zh-CN",
        source_file=str(epub_path),
        cover_image=cover_filename,
        voice_profile=voice_profile,
        chapters=chapter_metas,
    )
    write_json_atomically(book_dir / "book.json", manifest.to_dict())
    audit_book_polyphones(book_dir)
    return manifest


def restore_epub_illustrations(source: Path, book_dir: Path, native_helper: Path | None = None) -> int:
    manifest = json.loads((book_dir / "book.json").read_text(encoding="utf-8"))
    if source.suffix.lower() != ".epub" or Path(manifest.get("source_file", "")).resolve() != source.resolve():
        raise ValueError(t("pipeline.wrong_epub_source"))
    _, _, _, chapters = parse_epub(source, book_dir=book_dir, native_helper=native_helper)
    existing = {chapter["id"]: chapter for chapter in manifest["chapters"]}
    count = 0
    for chapter in chapters:
        if chapter.id not in existing:
            continue
        path = book_dir / existing[chapter.id]["alignment_file"]
        alignment = json.loads(path.read_text(encoding="utf-8"))
        old_text = [p for p in alignment["paragraphs"] if not p.get("image_file") and not p["id"].startswith("caption")]
        old_ids = {p["id"] for p in old_text}
        layout = _compile_reading_paragraphs(chapter.paragraphs, {}, [])
        additions = defaultdict(list)
        anchor = None
        for paragraph in reversed(layout):
            if paragraph.image_file or paragraph.id.startswith("caption"):
                additions[anchor].append(paragraph.to_dict())
            elif paragraph.id in old_ids:
                anchor = paragraph.id
        image_count = sum(bool(item.get("image_file")) for group in additions.values() for item in group)
        if not image_count:
            continue
        paragraphs = []
        for paragraph in old_text:
            paragraphs.extend(reversed(additions[paragraph["id"]]))
            paragraphs.append(paragraph)
        paragraphs.extend(reversed(additions[None]))
        alignment["paragraphs"] = paragraphs
        write_json_atomically(path, alignment)
        count += image_count
    return count


def sync_intro_chapters(book_dir: Path) -> dict:
    """将 scripts/author_intro.json 与 book_overview.json 同步合并到现有 book.json 与 alignments/，不动正文章节。"""
    manifest_path = book_dir / "book.json"
    if not manifest_path.exists():
        raise FileNotFoundError(t("pipeline.missing_manifest", path=manifest_path))

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    scripts_dir = book_dir / "scripts"
    overrides = load_pronunciation_overrides(scripts_dir / "pronunciation_overrides.json")

    intro_chapters = load_intro_chapters(scripts_dir)
    intro_metas = [_compile_parsed_chapter(ch, book_dir, overrides).to_dict() for ch in intro_chapters]

    existing_body = [
        ch for ch in manifest.get("chapters", [])
        if ch.get("kind") not in ("author_intro", "overview")
    ]
    merged = intro_metas + existing_body
    for idx, ch in enumerate(merged):
        ch["index"] = idx

    manifest["chapters"] = merged

    author_script = scripts_dir / "author_intro.json"
    if author_script.exists():
        try:
            meta = json.loads(author_script.read_text(encoding="utf-8"))
            if meta.get("author_gender") in ("male", "female", "unknown"):
                manifest["author_gender"] = meta["author_gender"]
        except Exception:
            pass

    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
    audit_book_polyphones(book_dir)
    return manifest


def probe_audio_duration_ms(audio_path: Path) -> int:
    cmd = [
        "ffprobe",
        "-v",
        "error",
        "-show_entries",
        "format=duration",
        "-of",
        "default=noprint_wrappers=1:nokey=1",
        str(audio_path),
    ]
    out = subprocess.check_output(cmd, text=True).strip()
    return int(round(float(out) * 1000))


def verify_book_package(book_dir: Path, require_audio: bool = True) -> list[str]:
    """校验 book.json、alignments/*.json 字符偏移与音频时间轴一致性。返回错误列表。"""
    errors: list[str] = []
    manifest_path = book_dir / "book.json"
    if not manifest_path.exists():
        return [t("verify.missing_manifest", path=manifest_path)]

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    for ch in manifest.get("chapters", []):
        cid = ch["id"]
        align_path = book_dir / ch["alignment_file"]
        if not align_path.exists():
            errors.append(t("verify.missing_alignment", cid=cid, path=align_path))
            continue

        align = json.loads(align_path.read_text(encoding="utf-8"))
        prev_end = 0
        for p in align.get("paragraphs", []):
            image = p.get("image_file")
            if image and (not re.fullmatch(r"images/[a-f0-9]{64}\.[a-z0-9]+", image) or not (book_dir / image).is_file()):
                errors.append(t("verify.missing_image", cid=cid, pid=p["id"], image=image))
            p_text = p["display_text"]
            for s in p.get("sentences", []):
                cs, ce = s["char_start"], s["char_end"]
                if p_text[cs:ce] != s["display_text"]:
                    errors.append(
                        t("verify.offset_mismatch", cid=cid, sid=s["id"], actual=repr(p_text[cs:ce]), expected=repr(s["display_text"]))
                    )
                if "[" in s["spoken_text"] and "]" in s["spoken_text"]:
                    errors.append(t("verify.footnote_leftover", cid=cid, sid=s["id"], spoken=s["spoken_text"]))
                if require_audio and ch.get("duration_ms", 0) > 0:
                    st, ed = s["start_ms"], s["end_ms"]
                    if not (st < ed):
                        errors.append(t("verify.invalid_interval", cid=cid, sid=s["id"], start=st, end=ed))
                    if st < prev_end:
                        errors.append(t("verify.time_overlap", cid=cid, sid=s["id"], prev_end=prev_end, start=st))
                    prev_end = ed

        audio_path = book_dir / ch["audio_file"]
        if require_audio and ch.get("duration_ms", 0) > 0 and audio_path.exists():
            real_ms = probe_audio_duration_ms(audio_path)
            decl_ms = int(align.get("duration_ms", 0))
            if abs(real_ms - decl_ms) > 200:
                errors.append(t("verify.duration_drift", cid=cid, real_ms=real_ms, decl_ms=decl_ms))
        elif require_audio and ch.get("duration_ms", 0) > 0:
            errors.append(t("verify.missing_audio", cid=cid, path=audio_path))

    return errors
