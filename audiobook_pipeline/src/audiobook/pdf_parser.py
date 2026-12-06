from __future__ import annotations

import json
import platform
import re
import subprocess
import tempfile
from pathlib import Path

from .audio_packager import _staged_output
from .book_images import native_import_command, save_book_image
from .i18n import t
from .models import ParsedChapter, ParsedParagraph


_CJK = re.compile(r"[\u3000-\u30ff\u3400-\u9fff\uff00-\uffef]")


def _text_paragraphs(text: str) -> list[str]:
    paragraphs = []
    for block in re.split(r"\n[^\S\n]*\n", text.replace("\r\n", "\n").replace("\r", "\n")):
        lines = [re.sub(r"\s+", " ", line).strip() for line in block.splitlines()]
        joined = ""
        for line in filter(None, lines):
            if not joined:
                joined = line
            elif _CJK.search(joined[-1]) and _CJK.search(line[0]):
                joined += line
            else:
                joined += " " + line
        if joined:
            paragraphs.append(joined)
    return paragraphs


def parse_pdf(
    source: Path, book_dir: Path, helper: Path | None = None
) -> tuple[str, str, str, list[ParsedChapter]]:
    if platform.system() != "Darwin":
        raise RuntimeError(t("pdf.macos_required"))
    with tempfile.TemporaryDirectory(prefix="yuting-pdf-") as folder:
        work = Path(folder)
        command = native_import_command(helper, "--yuting-read-pdf", "run", work)
        try:
            subprocess.run([*command, str(source.resolve()), str(work)], check=True)
        except (OSError, subprocess.CalledProcessError) as error:
            raise RuntimeError(t("pdf.import_failed")) from error
        result = json.loads((work / "pages.json").read_text(encoding="utf-8"))

        pages = result["pages"]
        ranges = {1: "第 1 页"}
        for bookmark in result["bookmarks"]:
            ranges[bookmark["page"]] = bookmark["title"]
        if not result["bookmarks"]:
            ranges = {}
            for start in range(1, len(pages) + 1, 20):
                end = min(start + 19, len(pages))
                ranges[start] = f"第 {start} 页" if start == end else f"第 {start}–{end} 页"
        starts = sorted(ranges)
        chapters = []
        for index, (first, stop) in enumerate(zip(starts, starts[1:] + [len(pages) + 1], strict=True), 1):
            paragraphs = []
            for number in range(first, stop):
                page = pages[number - 1]
                content = (work / page["filename"]).read_bytes()
                image = save_book_image(book_dir, content, "jpg")
                paragraphs.append(ParsedParagraph("body", "", read_aloud=False, image_file=image,
                                                  image_alt=f"第 {number} 页原图", pdf_page=number))
                paragraphs.extend(ParsedParagraph("body", text) for text in _text_paragraphs(page["text"]))
                if number == 1:
                    with _staged_output(book_dir / "cover.jpg") as staged:
                        staged.write_bytes(content)
            chapters.append(ParsedChapter(f"{index + 2:02d}_ch{index:02d}", index - 1, ranges[first], "chapter", paragraphs))
        title = (result.get("title") or "").strip() or source.stem
        author = (result.get("author") or "").strip() or "未知作者"
        return title, author, "cover.jpg", chapters
