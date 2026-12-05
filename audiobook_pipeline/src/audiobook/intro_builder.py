from __future__ import annotations

import json
from pathlib import Path
from typing import Optional

from .models import ChapterKind, ParsedChapter, ParsedParagraph


def build_chapter_from_script(
    chapter_id: str,
    index: int,
    title: str,
    kind: ChapterKind,
    paragraphs_data: list[dict],
) -> ParsedChapter:
    paragraphs = [
        ParsedParagraph(kind=item.get("kind", "body"), text=item["text"].strip())
        for item in paragraphs_data
        if item.get("text", "").strip()
    ]
    return ParsedChapter(
        id=chapter_id,
        index=index,
        title=title,
        kind=kind,
        paragraphs=paragraphs,
    )


def load_intro_chapters(scripts_dir: Path) -> list[ParsedChapter]:
    """从书籍的 scripts/ 目录加载作者简介与全书概览导读。"""
    chapters: list[ParsedChapter] = []
    specs: list[tuple[str, str, int, ChapterKind]] = [
        ("author_intro.json", "00_author", 0, "author_intro"),
        ("book_overview.json", "01_overview", 1, "overview"),
    ]
    for filename, cid, idx, kind in specs:
        path = scripts_dir / filename
        if not path.exists():
            continue
        data = json.loads(path.read_text(encoding="utf-8"))
        title = data.get("title") or ("作者简介" if kind == "author_intro" else "全书概览")
        paragraphs_data = data.get("paragraphs", [])
        chapters.append(build_chapter_from_script(cid, idx, title, kind, paragraphs_data))
    return chapters
