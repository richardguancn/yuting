from __future__ import annotations

import re
from dataclasses import replace

from .models import ParsedParagraph

READING_TEXT_VERSION = 1

_HAN = r"[\u3400-\u9fff]"
_NAME = r"[A-Z][A-Za-z'’.-]+"
_YEAR = r"\s*[,，]\s*\d{4}"
_OCR_NAME_SEPARATOR = re.compile(
    rf"(?<={_HAN})(?<![吗呢么嘛吧])(?<!如何|怎样|为何|是否)"
    rf"\?(?={_HAN}{{1,6}}\s*[(（]{_NAME}(?:(?:\s+{_NAME})+(?:{_YEAR})?|{_YEAR})\s*[)）])"
)
_HYPHENATED_NAME = re.compile(r"[(（][A-Za-z .,’'-]{1,75}[A-Za-z]-$")
_LATIN_CONTINUATION = re.compile(r"^[a-z]{2,}(?:[ A-Za-z.'’-]*?)\s*[)）]")
_FIGURE_CAPTION = re.compile(r"^[图表圈]\s*\d+\s*[—－-]\s*\d+")
_CHART_MARKER = re.compile(r"(?i)(?:[xy](?:[\s_—-]+[xy])?|低|中\s*高)")
_CHART_ROW = re.compile(r"(?:实验条件|实验组|控制组|实验处理\s+测量|观看.{1,10}\s+暴力行为)")
_PARAGRAPH_END = re.compile(r"[。！？；!?：:．.…][”’」』）】》\"')]*$")
_PAGE_HEADER = re.compile(r"(?:^\d+\s+第[一二三四五六七八九十\d]+[编章]|^第[一二三四五六七八九十\d]+[编章].{1,24}\s+\d+$)")
_BOX_ART = set("■◆●▲□◇○")


def _figure_label_indices(paragraphs: list[ParsedParagraph]) -> set[int]:
    labels: set[int] = set()
    for index, para in enumerate(paragraphs):
        if not _FIGURE_CAPTION.match(para.text):
            continue
        start = index
        while start > max(0, index - 16):
            previous = paragraphs[start - 1]
            if previous.image_file or previous.kind != "body" or len(previous.text) > 12 or _PARAGRAPH_END.search(previous.text):
                break
            if _FIGURE_CAPTION.match(previous.text) or _PAGE_HEADER.match(previous.text):
                break
            start -= 1
        group = paragraphs[start:index]
        if len(group) >= 2 and (
            any(_CHART_MARKER.fullmatch(p.text) for p in group)
            or sum(len(p.text) == 1 for p in group) >= 2
        ):
            labels.update(range(start, index))

    for index in range(1, len(paragraphs) - 1):
        if paragraphs[index - 1].text == "实验组" and paragraphs[index].text == "控制组":
            start, end = index - 1, index + 1
            while start > 0 and _CHART_ROW.fullmatch(paragraphs[start - 1].text):
                start -= 1
            while end < len(paragraphs) and _CHART_ROW.fullmatch(paragraphs[end].text):
                end += 1
            labels.update(range(start, end))
    return labels


def _short_ocr_line(para: ParsedParagraph) -> bool:
    return (
        para.kind == "body" and 8 <= len(para.text) <= 24
        and sum(char.isalnum() for char in para.text) >= 7
        and not (_FIGURE_CAPTION.match(para.text) or _PAGE_HEADER.match(para.text))
    )


def prepare_reading_paragraphs(paragraphs: list[ParsedParagraph]) -> list[ParsedParagraph]:
    """修复有明确证据的扫描换行，并保留图表文字供阅读器显示。"""
    graph_labels = _figure_label_indices(paragraphs)
    for index, para in enumerate(paragraphs):
        if not para.image_file and para.kind == "body" and (
            _PAGE_HEADER.fullmatch(para.text) or sum(char in _BOX_ART for char in para.text) >= max(3, len(para.text) // 2)
        ):
            graph_labels.add(index)
    # 成组的等宽短行是扫描换行。遇到真正的句尾或小节引导语时保持分段。
    wrapped: set[int] = set()
    start = 0
    while start < len(paragraphs):
        if start in graph_labels or not _short_ocr_line(paragraphs[start]):
            start += 1
            continue
        end = start + 1
        while end < len(paragraphs) and end not in graph_labels and _short_ocr_line(paragraphs[end]):
            end += 1
        if end - start >= 3:
            for index in range(start + 1, end):
                left, right = paragraphs[index - 1], paragraphs[index]
                if not _PARAGRAPH_END.search(left.text) and abs(len(left.text) - len(right.text)) <= 5:
                    wrapped.add(index)
            # 仅在明确的扫描行组末尾接回紧随其后的短尾句。
            if (end < len(paragraphs) and end not in graph_labels and paragraphs[end].kind == "body"
                    and len(paragraphs[end].text) <= 7 and _PARAGRAPH_END.search(paragraphs[end].text)
                    and not _PARAGRAPH_END.search(paragraphs[end - 1].text)):
                wrapped.add(end)
        start = end

    result: list[ParsedParagraph] = []
    for index, para in enumerate(paragraphs):
        if index in graph_labels:
            result.append(replace(para, read_aloud=False))
            continue
        if para.image_file:
            result.append(para)
            continue
        if result and result[-1].kind == para.kind == "body" and result[-1].read_aloud and not result[-1].image_file:
            previous = result[-1]
            left, right = previous.text, para.text
            if _HYPHENATED_NAME.search(left) and _LATIN_CONTINUATION.match(right):
                result[-1] = replace(previous, text=left[:-1] + right)
                continue
            if left.endswith("临t") and right.startswith("床领域"):
                result[-1] = replace(previous, text=left[:-1] + right)
                continue
            if left.endswith("的感") and right == "受":
                result[-1] = replace(previous, text=left + right)
                continue
            if index in wrapped:
                result[-1] = replace(previous, text=left + right)
                continue
        result.append(para)

    return [replace(para, text=_OCR_NAME_SEPARATOR.sub("·", para.text)) for para in result]
