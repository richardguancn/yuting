from __future__ import annotations

import json
import re
from itertools import chain
from pathlib import Path
from typing import Optional

from .models import ProsodyConfig, ProsodyLabel
from .polyphone import apply_polyphone_fixes

_CN_DIGITS = "零一二三四五六七八九"
_CN_UNITS = ["", "十", "百", "千"]
_CN_BIG_UNITS = ["", "万", "亿"]

DEFAULT_PRONUNCIATION_OVERRIDES: dict[str, str] = {}


def int_to_chinese(num: int) -> str:
    if num == 0:
        return "零"
    if num < 0:
        return "负" + int_to_chinese(-num)

    def section_to_cn(sec: int) -> str:
        res = []
        zero_flag = False
        unit_pos = 0
        while sec > 0:
            digit = sec % 10
            if digit == 0:
                if not zero_flag and res:
                    zero_flag = True
            else:
                if zero_flag:
                    res.append("零")
                    zero_flag = False
                res.append(_CN_DIGITS[digit] + _CN_UNITS[unit_pos])
            unit_pos += 1
            sec //= 10
        return "".join(reversed(res))

    parts: list[str] = []
    big_pos = 0
    need_zero = False
    while num > 0:
        sec = num % 10000
        if need_zero:
            parts.append("零")
        sec_str = section_to_cn(sec)
        if sec != 0:
            sec_str += _CN_BIG_UNITS[big_pos]
        parts.append(sec_str)
        need_zero = (0 < sec < 1000) and (num >= 10000)
        num //= 10000
        big_pos += 1

    out = "".join(reversed(parts))
    if out.startswith("一十"):
        out = out[1:]
    return out


def digits_to_year(year_str: str) -> str:
    return "".join(_CN_DIGITS[int(ch)] for ch in year_str)


def decimal_to_chinese(num_str: str) -> str:
    if "." not in num_str:
        return int_to_chinese(int(num_str))
    int_part, frac_part = num_str.split(".", 1)
    int_cn = int_to_chinese(int(int_part)) if int_part else "零"
    frac_cn = "".join(_CN_DIGITS[int(c)] for c in frac_part)
    return f"{int_cn}点{frac_cn}"


def load_pronunciation_overrides(path: Optional[Path]) -> dict[str, str]:
    merged = dict(DEFAULT_PRONUNCIATION_OVERRIDES)
    if path and path.exists():
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            merged.update({str(k): str(v) for k, v in data.items()})
    return merged


def normalize_for_tts(text: str, overrides: Optional[dict[str, str]] = None) -> str:
    """将展示文本转为适合 TTS 播报的规范化文本，仅作用于 spoken_text。"""
    s = text.strip()
    if not s:
        return s

    # 1. 移除残留脚注编号 [1]、［1］，并剥除译注/校注方括号外壳 [内容]
    s = re.sub(r"[\[［]\s*(?:\d+|注|洼)\s*[\]］]", "", s)
    s = re.sub(r"[\[［\]］]", " ", s)

    # 2. 规范章节与小节编号，例如 "1.1 父母的职责" -> "第1章第1节，父母的职责" / "第一节，父母的职责"
    m_sec = re.match(r"^(\d+)\.(\d+)\s+(.+)$", s)
    if m_sec:
        sec_no = int(m_sec.group(2))
        rest = m_sec.group(3)
        s = f"第{int_to_chinese(sec_no)}节，{rest}"

    # 3. 范围表达：10~20 / 10-20 岁/年/人/个
    s = re.sub(
        r"(\d+)\s*[~～\-—–]\s*(\d+)(?=\s*(?:岁|年|月|日|天|人|个|次|倍|%|％))",
        lambda m: f"{int_to_chinese(int(m.group(1)))}到{int_to_chinese(int(m.group(2)))}",
        s,
    )

    # 4. 百分比：35% / 3.5％ -> 百分之...
    s = re.sub(
        r"(\d+(?:\.\d+)?)\s*[%％]",
        lambda m: f"百分之{decimal_to_chinese(m.group(1))}",
        s,
    )

    # 5. 年份：1938年 -> 一九三八年
    s = re.sub(
        r"(?<!\d)(1[0-9]{3}|20[0-9]{2})年",
        lambda m: f"{digits_to_year(m.group(1))}年",
        s,
    )

    # 6. 普通小数与整数（使用 (?<!\d) / (?!\d) 确保紧邻汉字如 "1938年1月26日"、"54年"、"88岁" 也能准确转换）
    s = re.sub(
        r"(?<!\d)(\d+\.\d+)(?!\d)",
        lambda m: decimal_to_chinese(m.group(1)),
        s,
    )
    s = re.sub(
        r"(?<!\d)(\d{1,9})(?!\d)",
        lambda m: int_to_chinese(int(m.group(1))),
        s,
    )

    # 7. 特殊标点：破折号、省略号、多余括号与书名号衔接
    s = s.replace("——", "，").replace("—", "，")
    s = s.replace("……", "…")
    s = re.sub(r"[*•·]{2,}", " ", s)

    # 8. 中英混杂边界补全空格，帮助模型稳健切换语种音素
    s = re.sub(r"([\u4e00-\u9fff])([A-Za-z])", r"\1 \2", s)
    s = re.sub(r"([A-Za-z])([\u4e00-\u9fff])", r"\1 \2", s)
    s = re.sub(r"\s+", " ", s).strip()

    # 9. 应用多音字同音纠偏与自定义词典覆盖（仅修改 spoken_text）
    s, _ = apply_polyphone_fixes(s, custom_overrides=overrides)

    return s


_SENTENCE_ENDINGS = set("。！？；!?")
_CLOSING_QUOTES = set("”’」』）】》\"')")
_SUB_DELIMITERS = set("，,：:、．")
_TABLE_RULE = re.compile(r"[\u2500-\u257f]+")


def _parenthetical_positions(text: str) -> set[int]:
    starts: list[int] = []
    protected: set[int] = set()
    for index, char in enumerate(text):
        if char in "(（":
            starts.append(index)
        elif char in ")）]］】" and starts:
            start = starts.pop()
            if index - start <= 90:
                protected.update(range(start + 1, index))
    return protected


def has_readable_text(text: str) -> bool:
    """区分可朗读文字与纯标点、装饰符号等片段。"""
    return any(char.isalnum() for char in text)


def split_sentences_with_offsets(paragraph_text: str, max_chars: int = 85) -> list[tuple[str, int, int]]:
    """把段落拆分为句子，并保证 paragraph_text[start:end] == sentence_text。"""
    table_rules = list(_TABLE_RULE.finditer(paragraph_text))
    if not table_rules or sum(len(rule[0]) for rule in table_rules) < 3:
        return _split_prose(paragraph_text, max_chars)

    # 保留阅读器的图表原文；朗读时越过扫描得到的框线和散落的表格单元格。
    sentences = []
    start = 0
    for end, next_start in chain((rule.span() for rule in table_rules), [(len(paragraph_text), len(paragraph_text))]):
        part = paragraph_text[start:end]
        if sum(char.isalnum() for char in part) >= 8:
            sentences.extend((text, start + a, start + b) for text, a, b in _split_prose(part, max_chars))
        start = next_start
    return sentences


def _split_prose(paragraph_text: str, max_chars: int) -> list[tuple[str, int, int]]:
    n = len(paragraph_text)
    if n == 0:
        return []

    protected = _parenthetical_positions(paragraph_text)
    spans: list[tuple[int, int]] = []
    start = 0
    i = 0
    while i < n:
        ch = paragraph_text[i]
        if ch in _SENTENCE_ENDINGS and i not in protected:
            # 吸收连续标点（如 ！？ 或 ...）及闭合引号
            j = i + 1
            while j < n and (paragraph_text[j] in _SENTENCE_ENDINGS or paragraph_text[j] in _CLOSING_QUOTES):
                j += 1
            if j < n and paragraph_text[j - 1] in "”’」』" and paragraph_text[j] in "以而并来时":
                i = j
                continue
            # 跳过末尾空白，但保证 span 不包含前导尾随多余空格
            spans.append((start, j))
            k = j
            while k < n and paragraph_text[k].isspace():
                k += 1
            start = k
            i = k
            continue
        i += 1

    if start < n:
        spans.append((start, n))

    # 对超长单句在逗号/冒号处进一步切分意群，防止 TTS 长句气短或漏字
    final_spans: list[tuple[int, int]] = []
    for s_idx, e_idx in spans:
        # 去除首尾空白但保留准确 offset
        while s_idx < e_idx and paragraph_text[s_idx].isspace():
            s_idx += 1
        while e_idx > s_idx and paragraph_text[e_idx - 1].isspace():
            e_idx -= 1
        if s_idx >= e_idx:
            continue

        if e_idx - s_idx <= max_chars:
            final_spans.append((s_idx, e_idx))
            continue

        # 按子句边界切分
        cur = s_idx
        while e_idx - cur > max_chars:
            cut = -1
            limit = min(e_idx - 8, cur + max_chars)
            before = range(limit, cur + 18, -1)
            after = range(limit + 1, e_idx - 7)
            for pos in chain(before, after):
                if pos in protected or paragraph_text[pos] not in _SUB_DELIMITERS:
                    continue
                if paragraph_text[pos - 1].isdigit() and paragraph_text[pos + 1].isdigit():
                    continue
                if paragraph_text[pos] == ":" and paragraph_text[pos + 1:pos + 3] == "//":
                    continue
                cut = pos + 1
                break
            if cut == -1:
                break
            sub_s, sub_e = cur, cut
            while sub_s < sub_e and paragraph_text[sub_s].isspace():
                sub_s += 1
            while sub_e > sub_s and paragraph_text[sub_e - 1].isspace():
                sub_e -= 1
            if sub_s < sub_e:
                final_spans.append((sub_s, sub_e))
            cur = cut
            while cur < e_idx and paragraph_text[cur].isspace():
                cur += 1
        if cur < e_idx:
            final_spans.append((cur, e_idx))

    sentences = []
    for s_idx, e_idx in final_spans:
        text = paragraph_text[s_idx:e_idx]
        if has_readable_text(text):
            sentences.append((text, s_idx, e_idx))
    return sentences


_REFLECTION_KEYWORDS = (
    "痛苦",
    "焦虑",
    "创伤",
    "恨意",
    "讨厌",
    "压抑",
    "孤独",
    "委屈",
    "恐惧",
    "愤怒",
    "可怜",
    "悲哀",
    "逃避",
    "窒息",
    "绝望",
    "羞耻",
)


def classify_prosody(
    sentence_text: str,
    paragraph_kind: str,
    is_last_in_paragraph: bool,
    is_first_heading: bool = False,
) -> ProsodyConfig:
    """根据句型、段落类型与情感关键词决定停顿与自然语言语调指令。"""
    if paragraph_kind == "heading":
        return ProsodyConfig(
            label="heading",
            pause_before_ms=250 if not is_first_heading else 0,
            pause_after_ms=1200,
            instruct="沉稳庄重，清晰播报章节标题，语速偏慢",
        )

    if paragraph_kind == "subheading":
        return ProsodyConfig(
            label="subheading",
            pause_before_ms=400,
            pause_after_ms=800,
            instruct="清晰温和，略带停顿感，自然过渡到小节内容",
        )

    extra_para_pause = 380 if is_last_in_paragraph else 0

    stripped = sentence_text.strip()
    has_dialogue = ("“" in stripped and "”" in stripped) or ("「" in stripped and "」" in stripped)
    quote_chars = sum(len(m.group(1)) for m in re.finditer(r"[“「]([^”」]+)[”」]", stripped))
    is_dialogue = (
        (has_dialogue and len(stripped) <= 45)
        or ("：“" in stripped)
        or ("：「" in stripped)
        or (len(stripped) > 0 and quote_chars / len(stripped) >= 0.25)
    )
    is_question = stripped.endswith(("？", "?", "？”", "?”"))
    is_exclamation = stripped.endswith(("！", "!", "！”", "!\""))

    if is_dialogue:
        label: ProsodyLabel = "dialogue"
        return ProsodyConfig(
            label=label,
            pause_before_ms=0,
            pause_after_ms=350 + extra_para_pause,
            instruct="略带情感张力与角色代入感，语气自然生动，区分于旁白",
        )

    if is_question:
        return ProsodyConfig(
            label="question",
            pause_before_ms=0,
            pause_after_ms=450 + extra_para_pause,
            instruct="带有启发与沉思感的疑问语调，句尾微扬，温和自然",
        )

    if is_exclamation:
        return ProsodyConfig(
            label="exclamation",
            pause_before_ms=0,
            pause_after_ms=450 + extra_para_pause,
            instruct="语气坚定有力，情感饱满但克制有度",
        )

    if paragraph_kind == "quote" or any(kw in stripped for kw in _REFLECTION_KEYWORDS):
        return ProsodyConfig(
            label="reflection",
            pause_before_ms=0,
            pause_after_ms=380 + extra_para_pause,
            instruct="低沉温和、富有同理心与洞察力，语速略缓，娓娓道来",
        )

    return ProsodyConfig(
        label="narration",
        pause_before_ms=0,
        pause_after_ms=320 + extra_para_pause,
        instruct="温和沉稳的学者讲述口吻，吐字清晰，节奏舒缓自然",
    )
