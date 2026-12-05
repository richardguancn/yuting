from __future__ import annotations

import json
import re
from collections import Counter
from pathlib import Path
from typing import Optional

# 严格挑选声母、韵母、声调完全一致且为单音高频字的同音替代词。
# 仅作用于 TTS 播报文本（spoken_text），展示文本（display_text）绝不改动。
POLYPHONE_SPOKEN_MAP: dict[str, str] = {
    # 保护固定词组，避免被末尾的“地”规则误改
    "死心塌地": "死心塌地",
    "幕天席地": "幕天席地",
    "脚踏实地": "脚踏实地",
    # 长 (zhǎng) -> 掌 (zhǎng)
    "长不大": "掌不大",
    "长不高": "掌不高",
    "长成": "掌成",
    "长高": "掌高",
    "长大": "掌大",
    "成长": "成掌",
    "家长": "家掌",
    "长辈": "掌辈",
    "年长": "年掌",
    "助长": "助掌",
    "生长": "生掌",
    "长子": "掌子",
    "长女": "掌女",
    "长孙": "掌孙",
    "痴长": "痴掌",
    "见长": "见掌",
    # 创 (chuāng) -> 窗 (chuāng)
    "创伤": "窗伤",
    "重创": "众窗",
    "创口": "窗口",
    "创痛": "窗痛",
    # 角 (jué) -> 决 (jué)
    "角色": "决色",
    "主角": "主决",
    "配角": "配决",
    "角逐": "决逐",
    # 强 (qiǎng / jiàng) -> 抢 / 匠
    "强迫": "抢迫",
    "勉强": "勉抢",
    "牵强": "牵抢",
    "强求": "抢求",
    "强颜": "抢颜",
    "倔强": "倔匠",
    # 为 (wéi) -> 维 (wéi)
    "为人处世": "维人楚世",
    "为人父母": "维人父母",
    "为人父": "维人父",
    "为人母": "维人母",
    "为人师": "维人师",
    "难为": "难维",
    # 给 (jǐ) -> 己 (jǐ)
    "自给自足": "自己自足",
    "给予": "己予",
    "供给": "供己",
    "补给": "补己",
    # 恶 (wù) -> 误 (wù)
    "深恶痛绝": "深误痛绝",
    "憎恶": "憎误",
    "厌恶": "厌误",
    "可恶": "可误",
    "好恶": "号误",
    # 称 (chèn) -> 衬 (chèn)
    "称职": "衬职",
    "称心": "衬心",
    "对称": "对衬",
    "相称": "相衬",
    # 省 (xǐng) -> 醒 (xǐng)
    "发人深省": "发人深醒",
    "不省人事": "不醒人事",
    "反省": "反醒",
    "自省": "自醒",
    "省悟": "醒悟",
    # 处 (chǔ) -> 楚 (chǔ)
    "设身处地": "设身楚地",
    "相处": "相楚",
    "处于": "楚于",
    "处境": "楚境",
    "处理": "楚理",
    "处世": "楚世",
    "惩处": "惩楚",
    "处分": "楚分",
    # 假 (jiǎ) -> 甲 (jiǎ)
    "假性": "甲性",
    # 埋 (mán) -> 蛮 (mán)
    "埋怨": "蛮怨",
    # 背 (bēi) -> 杯 (bēi)
    "背负": "杯负",
    # 数 (shǔ) -> 暑 (shǔ)
    "数以万计": "暑以万计",
    "数不胜数": "暑不胜暑",
    "屈指可数": "屈指可暑",
    # 擂 (léi) -> 雷 (léi)
    "自吹自擂": "自吹自雷",
    # 重 (zhòng) -> 众 (zhòng)
    "重疾": "众疾",
    "重担": "众担",
    "重任": "众任",
    # 当 (dàng) -> 档 (dàng)
    "当作": "档作",
    "当成": "档成",
    "恰当": "恰档",
    "妥当": "妥档",
    "上当": "上档",
    # 削 (xuē) -> 薛 (xuē)
    "剥削": "剥薛",
    "削弱": "薛弱",
    # 禁 (jīn) -> 今 (jīn)
    "情不自禁": "情不自今",
    "忍俊不禁": "忍俊不今",
    "禁不住": "今不住",
    # 宁 (nìng) -> 佞 (nìng)
    "宁可": "佞可",
    "宁愿": "佞愿",
    # 只 (zhǐ) -> 止 (zhǐ)
    "只得": "止得",
    # 副词/状语助词“地”(de) -> 的
    "不由自主地": "不由自主的",
    "不知不觉地": "不知不觉的",
    "肆无忌惮地": "肆无忌惮的",
    "无条件地": "无条件的",
    "一点点地": "一点点的",
    "一味地": "一味的",
    "不停地": "不停的",
    "默默地": "默默的",
    "悄悄地": "悄悄的",
    "拼命地": "拼命的",
    "彻底地": "彻底的",
    "深深地": "深深的",
    "自然地": "自然的",
    "慢慢地": "慢慢的",
    "轻轻地": "轻轻的",
    "静静地": "静静的",
    "狠狠地": "狠狠的",
    "冷冷地": "冷冷的",
    "傻傻地": "傻傻的",
    "乖乖地": "乖乖的",
    "暗暗地": "暗暗的",
    "盲目地": "盲目的",
}


def apply_polyphone_fixes(
    text: str,
    custom_overrides: Optional[dict[str, str]] = None,
) -> tuple[str, list[tuple[str, str]]]:
    """按词长降序一次扫描替换多音字，返回 (修正后播报文本, 命中的替换列表)。"""
    merged = dict(POLYPHONE_SPOKEN_MAP)
    if custom_overrides:
        merged.update(custom_overrides)

    # 过滤掉纯透传未改动的表项（保护词仍保留在正则中以拦截短词误匹配）
    keys_sorted = sorted(merged.keys(), key=len, reverse=True)
    if not keys_sorted:
        return text, []

    pattern = re.compile("|".join(re.escape(k) for k in keys_sorted))
    hits: list[tuple[str, str]] = []

    def _repl(m: re.Match[str]) -> str:
        src = m.group(0)
        dst = merged[src]
        if src != dst:
            hits.append((src, dst))
        return dst

    out = pattern.sub(_repl, text)
    return out, hits


def audit_book_polyphones(book_dir: Path) -> Path:
    """扫描全书 alignments/*.json 中的多音字纠偏命中统计并写出审计报告。"""
    align_dir = book_dir / "alignments"
    scripts_dir = book_dir / "scripts"
    scripts_dir.mkdir(parents=True, exist_ok=True)
    overrides_path = scripts_dir / "pronunciation_overrides.json"
    custom: dict[str, str] = {}
    if overrides_path.exists():
        raw = json.loads(overrides_path.read_text(encoding="utf-8"))
        if isinstance(raw, dict):
            custom = {str(k): str(v) for k, v in raw.items()}

    counts: Counter[str] = Counter()
    examples: dict[str, list[str]] = {}
    per_chapter: dict[str, int] = {}

    for ap in sorted(align_dir.glob("*.json")):
        data = json.loads(ap.read_text(encoding="utf-8"))
        cid = data["chapter_id"]
        ch_hits = 0
        for p in data.get("paragraphs", []):
            for s in p.get("sentences", []):
                _, hits = apply_polyphone_fixes(s["display_text"], custom_overrides=custom)
                for src, dst in hits:
                    key = f"{src} -> {dst}"
                    counts[key] += 1
                    ch_hits += 1
                    if key not in examples:
                        examples[key] = []
                    if len(examples[key]) < 2:
                        examples[key].append(f"[{cid}/{s['id']}] {s['display_text']}")
        per_chapter[cid] = ch_hits

    report = {
        "total_replacements": sum(counts.values()),
        "unique_rules_hit": len(counts),
        "per_chapter_hits": per_chapter,
        "rules_summary": [
            {"rule": k, "count": v, "examples": examples.get(k, [])}
            for k, v in counts.most_common()
        ],
    }
    out_path = scripts_dir / "polyphone_report.json"
    out_path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    return out_path
