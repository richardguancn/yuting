from __future__ import annotations

import hashlib
import json
import re
import subprocess
import tempfile
import time
import unicodedata
from pathlib import Path
from urllib.parse import quote, unquote, urlencode, urlsplit
from urllib.request import Request, urlopen

import numpy as np
import soundfile as sf

from .i18n import emit_event, t
from .intro_generator import _clean_author_name
from .voice_clone import find_clean_speech_window, prepare_reference_audio

_USER_AGENT = "YuTingServer/1.0 (local audiobook author-voice lookup)"
_WIKIDATA_API = "https://www.wikidata.org/w/api.php"
_COMMONS_API = "https://commons.wikimedia.org/w/api.php"
_RECORDING_FORMATS = {".flac", ".mp3", ".oga", ".ogg", ".opus", ".wav", ".webm"}
_MIN_SAMPLE_SECONDS = 3
_MAX_DOWNLOAD_BYTES = 50 * 1024 * 1024


def _name_key(name: str) -> str:
    return "".join(c for c in unicodedata.normalize("NFKC", name).casefold() if c.isalnum())


def _api_json(endpoint: str, **params) -> dict:
    url = f"{endpoint}?{urlencode(dict(format='json', **params))}"
    with urlopen(Request(url, headers={"User-Agent": _USER_AGENT}), timeout=6) as response:
        data = json.load(response)
    if "error" in data:
        raise OSError(t("public_voice.wiki_error"))
    return data


def _author_entity(author: str, sources: list[str]) -> str | None:
    name_key = _name_key(author)
    language = "ja" if re.search(r"[ぁ-ヿ]", author) else "zh" if re.search(r"[\u3400-\u9fff]", author) else "en"
    search = _api_json(_WIKIDATA_API, action="wbsearchentities", search=author, language=language, limit=10)
    exact_ids = {
        hit["id"]
        for hit in search.get("search", [])
        if re.fullmatch(r"Q\d+", hit.get("id", ""))
        and name_key in {_name_key(hit.get("label", "")), _name_key(hit.get("match", {}).get("text", ""))}
    }
    if len(exact_ids) == 1:
        return exact_ids.pop()
    if not exact_ids:
        return None

    # 导读里的作者条目只能用于消歧，不能单独作为作者与录音匹配的依据。
    for source in sources[:5]:
        if not isinstance(source, str):
            continue
        parts = urlsplit(source)
        site = re.fullmatch(r"([a-z-]+)\.wikipedia\.org", parts.netloc)
        if parts.scheme != "https" or not site or not parts.path.startswith("/wiki/"):
            continue
        title = unquote(parts.path.removeprefix("/wiki/")).replace("_", " ")
        if not title or "|" in title:
            continue
        data = _api_json(
            _WIKIDATA_API, action="wbgetentities", sites=f"{site[1]}wiki", titles=title, props="info", redirects="yes",
        )
        matches = exact_ids.intersection(data.get("entities", {}))
        if len(matches) == 1:
            return matches.pop()
    return None


def _commons_recordings(entity: str) -> list[str]:
    data = _api_json(_WIKIDATA_API, action="wbgetclaims", property="P990", entity=entity)
    recordings = []
    claims = data.get("claims", {}).get("P990", [])
    for claim in sorted(claims, key=lambda item: item.get("rank") != "preferred"):
        name = claim.get("mainsnak", {}).get("datavalue", {}).get("value")
        if claim.get("rank") == "deprecated" or not isinstance(name, str):
            continue
        if "/" in name or Path(name).suffix.lower() not in _RECORDING_FORMATS:
            continue
        recordings.append(name)
    return list(dict.fromkeys(recordings))[:3]


def _commons_media_urls(filename: str, encoded_name: str) -> list[str]:
    original = f"https://commons.wikimedia.org/wiki/Special:FilePath/{encoded_name}"
    try:
        data = _api_json(
            _COMMONS_API, action="query", formatversion=2, prop="videoinfo",
            viprop="derivatives", titles=f"File:{filename}",
        )
    except (OSError, ValueError):
        return [original]

    variants = [
        item
        for page in data.get("query", {}).get("pages", [])
        for info in page.get("videoinfo", [])
        for item in info.get("derivatives", [])
        if item.get("type", "").startswith("audio/")
        and item.get("src", "").startswith("https://upload.wikimedia.org/")
    ]
    if variants:
        smallest = min(variants, key=lambda item: item.get("bandwidth") or float("inf"))
        return [smallest["src"], original]
    return [original]


def _download_recording(url: str, destination: Path) -> None:
    request = Request(url, headers={"User-Agent": _USER_AGENT})
    deadline = time.monotonic() + 20
    with urlopen(request, timeout=6) as response, destination.open("wb") as output:
        final_url = urlsplit(response.geturl())
        if final_url.scheme != "https" or final_url.netloc not in {"commons.wikimedia.org", "upload.wikimedia.org"}:
            raise OSError(t("public_voice.untrusted_redirect"))
        if response.headers.get_content_type() == "text/html":
            raise OSError(t("public_voice.html_instead_of_audio"))
        remaining = _MAX_DOWNLOAD_BYTES
        while remaining > 0 and time.monotonic() < deadline:
            try:
                chunk = response.read1(min(65536, remaining))
            except TimeoutError:
                if output.tell() == 0:
                    raise
                break
            if not chunk:
                break
            output.write(chunk)
            remaining -= len(chunk)
        # 只需要短参考片段，达到上限时由后续解码与时长检查判断已下载的内容是否足够。


def _usable_sample(path: Path) -> bool:
    try:
        audio, rate = sf.read(path, frames=24_000 * 12, dtype="float32")
    except (OSError, RuntimeError, ValueError):
        return False
    return len(audio) >= rate * _MIN_SAMPLE_SECONDS and float(np.sqrt(np.mean(audio ** 2))) > 0.008


def find_public_author_voice(book_dir: Path, author: str, sources: list[str] | None = None) -> Path | None:
    author = _clean_author_name(author)
    if not _name_key(author) or author == "未知作者":
        return None

    cache = book_dir / "voice" / ".public-author"
    index = cache / f"{hashlib.sha256(_name_key(author).encode()).hexdigest()[:16]}.json"
    try:
        saved = json.loads(index.read_text(encoding="utf-8"))
        cached_audio = saved.get("file", "")
        if re.fullmatch(r"author_[a-f0-9]{16}\.wav", cached_audio) and _usable_sample(cache / cached_audio):
            print(t("public_voice.using_cached", source=saved["source"]), flush=True)
            return cache / cached_audio
    except (OSError, ValueError, AttributeError, KeyError, TypeError):
        pass

    if sources is None:
        try:
            script = json.loads((book_dir / "scripts/author_intro.json").read_text(encoding="utf-8"))
            listed = script.get("sources") if isinstance(script, dict) else None
            sources = listed if isinstance(listed, list) else []
        except (OSError, ValueError):
            sources = []

    print(t("public_voice.checking", author=author), flush=True)
    try:
        entity = _author_entity(author, sources)
        recordings = _commons_recordings(entity) if entity else []
    except (OSError, ValueError) as exc:
        print(t("public_voice.lookup_unavailable", exc=exc), flush=True)
        return None

    for filename in recordings:
        encoded_name = quote(filename.replace(" ", "_"), safe="")
        source = f"https://commons.wikimedia.org/wiki/File:{encoded_name}"
        try:
            cache.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(dir=cache) as folder:
                staging = Path(folder)
                media = staging / "recording"
                decoded = staging / "decoded.wav"
                sample = staging / "sample.wav"
                for media_url in _commons_media_urls(filename, encoded_name):
                    try:
                        _download_recording(media_url, media)
                        prepare_reference_audio(media, decoded, duration_sec=45)
                        start, duration = find_clean_speech_window(decoded)
                        prepare_reference_audio(decoded, sample, start_sec=start, duration_sec=duration)
                        if _usable_sample(sample):
                            break
                    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError):
                        continue
                else:
                    print(t("public_voice.recording_unusable", source=source), flush=True)
                    continue

                digest = hashlib.sha256(sample.read_bytes()).hexdigest()[:16]
                result = cache / f"author_{digest}.wav"
                sample.replace(result)
                record = staging / "source.json"
                record.write_text(json.dumps({"file": result.name, "source": source}), encoding="utf-8")
                record.replace(index)
                emit_event("library_changed")
                print(t("public_voice.using_fetched", source=source), flush=True)
                return result
        except OSError as exc:
            print(t("public_voice.save_failed", exc=exc), flush=True)
            return None
    return None
