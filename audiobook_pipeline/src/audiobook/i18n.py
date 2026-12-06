from __future__ import annotations

import json
import os
from functools import lru_cache
from pathlib import Path

SUPPORTED_LANGUAGES = (
    "zh-Hans",
    "zh-Hant",
    "en",
    "ja",
    "ko",
    "es",
    "fr",
    "de",
    "pt-BR",
    "it",
)

_LOCALES_PATH = Path(__file__).with_name("locales.json")


@lru_cache(maxsize=1)
def _load_locales() -> dict[str, dict[str, str]]:
    return json.loads(_LOCALES_PATH.read_text(encoding="utf-8"))


def normalize_language(raw: str | None) -> str:
    if not raw or not raw.strip():
        return "zh-Hans"
    lower = raw.strip().lower().replace("_", "-")
    if lower.startswith(("zh-hant", "zh-tw", "zh-hk", "zh-mo")):
        return "zh-Hant"
    if lower.startswith("zh"):
        return "zh-Hans"
    if lower.startswith("pt"):
        return "pt-BR"
    for lang in ("en", "ja", "ko", "es", "fr", "de", "it"):
        if lower == lang or lower.startswith(f"{lang}-"):
            return lang
    return "en"


def get_language() -> str:
    return normalize_language(os.environ.get("YUTING_LANG"))


def t(key: str, **kwargs: object) -> str:
    catalog = _load_locales()
    entry = catalog.get(key)
    if entry is None:
        template = key
    else:
        lang = get_language()
        template = entry.get(lang) or entry.get("en") or entry.get("zh-Hans") or key
    return template.format(**kwargs) if kwargs else template


def emit_event(event: str, **payload: object) -> None:
    if os.environ.get("YUTING_EVENTS") != "1":
        return
    data = {"event": event, **payload}
    print(f"@@YUTING_EVENT:{json.dumps(data, ensure_ascii=False)}", flush=True)
