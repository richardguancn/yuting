from __future__ import annotations

import json
import re
import ssl
import urllib.parse
import urllib.request
import unicodedata
from pathlib import Path
from typing import Optional

from .audio_packager import write_json_atomically
from .i18n import t
from .epub_parser import (
    extract_epub_context,
    is_author_bio_title,
    is_book_synopsis_title,
    is_intro_context_chapter,
)
from .models import AuthorGender

_USER_AGENT = "YuTingServer/1.0 (https://github.com/yuting-audiobook)"
_LEGACY_SOURCE_SUFFIX = "》随书前言、目录及导语原文"


def _clean_author_name(author: str) -> str:
    cleaned = re.sub(r"^[\[\(（【][^\]\)）】]{1,8}[\]\)）】]\s*", "", author or "")
    cleaned = re.sub(r"\s*[\[\(（【].*?[\]\)）】]\s*$", "", cleaned)
    return cleaned.strip()


def _clean_book_title(title: str) -> str:
    return re.sub(r"（[^）]*）|\([^\)]*\)", "", title or "").strip() or (title or "").strip()


def _http_get_json(url: str, timeout: float = 8.0) -> Optional[dict]:
    req = urllib.request.Request(url, headers={"User-Agent": _USER_AGENT, "Accept": "application/json"})
    ctx = ssl.create_default_context()
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except Exception:
        return None


def _identity_text(text: str) -> str:
    return " ".join(unicodedata.normalize("NFKC", text).replace("_", " ").casefold().split())


def _is_relevant_wiki_summary(page_title: str, extract: str, author: str, book_title: str) -> bool:
    # 专业和姓氏相同无法确定身份，同名词条还必须提及这本书。
    if _identity_text(_clean_author_name(page_title)) != _identity_text(author):
        return False
    title = _identity_text(_clean_book_title(book_title))
    if len(title) < 2:
        return False
    summary = _identity_text(extract)
    if re.search(r"[\u3400-\u9fff]", title):
        return f"《{title}》" in summary or (len(title) >= 4 and title in summary)
    return re.search(rf"(?<!\w){re.escape(title)}(?!\w)", summary) is not None


def fetch_wikipedia_author_info(author: str, book_title: str) -> dict:
    """仅返回姓名及作品均与书籍相符的中英文维基百科作者摘要。"""
    clean_author = _clean_author_name(author)
    if not clean_author or clean_author == "未知作者":
        return {"sources": [], "summaries": []}

    sources: list[str] = []
    summaries: list[str] = []

    search_queries: list[tuple[str, str]] = [("zh", clean_author)]
    if re.search(r"[A-Za-z]", clean_author):
        search_queries.append(("en", clean_author))
    else:
        search_queries.append(("zh", f'{clean_author} "{_clean_book_title(book_title)}"'))

    seen_urls: set[str] = set()
    for lang, query in search_queries:
        if not query:
            continue
        search_url = (
            f"https://{lang}.wikipedia.org/w/api.php?"
            + urllib.parse.urlencode(
                {
                    "action": "query",
                    "list": "search",
                    "srsearch": query,
                    "format": "json",
                    "srlimit": 3,
                }
            )
        )
        res = _http_get_json(search_url)
        hits = (res or {}).get("query", {}).get("search", [])
        for item in hits:
            page_title = item.get("title", "")
            if not page_title or _identity_text(_clean_author_name(page_title)) != _identity_text(clean_author):
                continue
            summary_url = (
                f"https://{lang}.wikipedia.org/api/rest_v1/page/summary/"
                + urllib.parse.quote(page_title.replace(" ", "_"))
            )
            page_data = _http_get_json(summary_url)
            if not page_data or page_data.get("type") == "disambiguation":
                continue
            extract = (page_data.get("extract") or "").strip()
            resolved_title = page_data.get("title") or page_title
            page_url = (
                page_data.get("content_urls", {}).get("desktop", {}).get("page")
                or f"https://{lang}.wikipedia.org/wiki/{urllib.parse.quote(resolved_title.replace(' ', '_'))}"
            )
            if page_url in seen_urls:
                continue
            if _is_relevant_wiki_summary(resolved_title, extract, clean_author, book_title):
                seen_urls.add(page_url)
                sources.append(page_url)
                summaries.append(f"[{lang}.wikipedia: {resolved_title}] {extract}")
                break

    return {"sources": sources, "summaries": summaries}


def _collect_context_from_book_dir(book_dir: Path) -> dict:
    manifest_path = book_dir / "book.json"
    context: dict = {
        "title": book_dir.name,
        "author": "未知作者",
        "author_bio_text": "",
        "synopsis_text": "",
        "preface_text": "",
        "afterword_text": "",
        "chapters": [],
    }
    if not manifest_path.exists():
        return context

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    context["title"] = manifest.get("title") or book_dir.name
    context["author"] = manifest.get("author") or "未知作者"

    src = manifest.get("source_file")
    if src and Path(src).suffix.lower() == ".epub" and Path(src).exists():
        try:
            return extract_epub_context(Path(src))
        except Exception:
            pass

    preface_chunks: list[str] = []
    afterword_chunks: list[str] = []
    bio_chunks: list[str] = []
    synopsis_chunks: list[str] = []
    chapters_info: list[dict] = []
    for ch in manifest.get("chapters", []):
        kind = ch.get("kind", "chapter")
        if kind in ("author_intro", "overview"):
            continue
        title = ch.get("title", "")
        align_path = book_dir / (ch.get("alignment_file") or f"alignments/{ch['id']}.json")
        body: list[str] = []
        if align_path.is_file():
            try:
                align = json.loads(align_path.read_text(encoding="utf-8"))
                body = [
                    p["display_text"] for p in align.get("paragraphs", [])
                    if p.get("display_text") and p.get("kind") != "heading" and p["display_text"] != title
                ]
            except (OSError, ValueError):
                pass
        if is_author_bio_title(title):
            bio_chunks.extend(body[:8])
        elif is_book_synopsis_title(title):
            synopsis_chunks.extend(body[:6])
        elif kind == "preface" and body:
            preface_chunks.append(f"【{title}】\n" + "\n".join(body[:10]))
        elif kind == "epilogue" and "后记" in title and body:
            afterword_chunks.append(f"【{title}】\n" + "\n".join(body[:12]))
        elif is_intro_context_chapter(title, kind):
            chapters_info.append({"title": title, "lead": " ".join(body[:4])})

    context["author_bio_text"] = "\n".join(bio_chunks)
    context["synopsis_text"] = "\n\n".join(synopsis_chunks)
    context["preface_text"] = "\n\n".join(preface_chunks)
    context["afterword_text"] = "\n\n".join(afterword_chunks)
    context["chapters"] = chapters_info
    return context


def _call_openai_compatible_llm(
    base_url: str,
    api_key: str,
    model: str,
    context: dict,
    wiki_info: dict,
    author_gender: AuthorGender,
) -> Optional[dict]:
    clean_base = base_url.strip().rstrip("/")
    if not clean_base or not model.strip():
        return None

    endpoint = clean_base if clean_base.endswith("/chat/completions") else f"{clean_base}/chat/completions"
    system_prompt = (
        "你是有声书专业导读撰稿人，风格温和、清晰、适合中文有声书口语播报（类似精品播客与微信读书导读）。\n"
        "严格遵循以下事实约束：\n"
        "1. 只能依据下面提供的【书内原文摘录】与【权威百科检索摘要】撰写，绝对禁止胡编未出现的生卒年份、虚构奖项或未提及的经历。\n"
        "2. 作者生平只能依据【随书作者信息】或【百科检索摘要】，缺少资料时省略。前言和章节中提到的人物不能当作本书作者。"
        "前言或译序的署名与本书作者不同时，不能把前言中的话归给作者。写作缘起、初衷和版本也仅在有依据时介绍。\n"
        "3. 导读二（book_overview）用自己的话讲清作品的主线。小说从人物的处境和主要冲突切入，保留结局的悬念。"
        "知识类作品讲清核心问题和主要观点。前言、作者介绍属于参考资料，不算正文章节。"
        "不得拼接原文片段、罗列目录或写套话。材料不足时，只写能确认的内容。\n"
        "4. 输出严格合法 JSON，不要包含 Markdown 代码块之外的多余文字，字段如下：\n"
        '{"author_gender": "male|female|unknown", '
        '"author_intro_title": "作者简介：<作者名>", '
        '"author_paragraphs": ["第一段...", "第二段...", "第三段..."], '
        '"overview_title": "全书概览：《<书名>》", '
        '"overview_paragraphs": ["第一段...", "第二段...", "第三段..."]}\n'
        "写成适合朗读的自然段，每段使用完整句子。材料充足时写 3 到 4 段，避免为满足篇幅而重复。"
    )

    chapters = context.get("chapters", [])
    if len(chapters) > 14:
        indices = [round(i * (len(chapters) - 1) / 13) for i in range(14)]
        chapters = [chapters[i] for i in indices]
    chapter_lines = "\n".join(
        f"- {c['title']}: {_source_excerpt(c['lead'], 400)}" for c in chapters
    )
    wiki_lines = "\n".join(wiki_info.get("summaries", [])) or "（未检索到匹配维基百科词条，请仅依据书内一手资料撰写，不要编造履历年份）"

    user_prompt = (
        f"书名：《{context['title']}》\n"
        f"作者：{context['author']}（已知性别提示：{author_gender}）\n\n"
        f"【百科检索摘要】\n{wiki_lines}\n\n"
        f"【随书作者信息】\n{context.get('author_bio_text') or '（无单独作者页）'}\n\n"
        f"【随书内容简介】\n{_source_excerpt(context.get('synopsis_text', ''), 1000) or '（无）'}\n\n"
        f"【前言/译序原文摘录】\n{_source_excerpt(context.get('preface_text', ''), 2800) or '（无）'}\n\n"
        f"【后记原文摘录】\n{_source_excerpt(context.get('afterword_text', ''), 4500) or '（无）'}\n\n"
        f"【正文章节及部分开篇资料】\n{chapter_lines or '（无）'}\n"
    )

    payload = {
        "model": model.strip(),
        "temperature": 0.3,
        "response_format": {"type": "json_object"},
        "messages": [
            {"role": "system", "content": system_prompt},
            {"role": "user", "content": user_prompt},
        ],
    }

    headers = {
        "Content-Type": "application/json",
        "User-Agent": _USER_AGENT,
    }
    if api_key.strip():
        headers["Authorization"] = f"Bearer {api_key.strip()}"

    req = urllib.request.Request(
        endpoint,
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        content = data["choices"][0]["message"]["content"].strip()
        if content.startswith("```"):
            content = re.sub(r"^```(?:json)?\s*|\s*```$", "", content, flags=re.DOTALL).strip()
        parsed = json.loads(content)
        if isinstance(parsed, dict):
            return parsed
    except Exception as exc:
        print(t("intro.llm_failed", exc=exc), flush=True)
    return None


def _source_excerpt(text: str, limit: int) -> str:
    if len(text) <= limit:
        return text
    excerpt = text[:limit]
    endings = list(re.finditer(r'[。！？!?]+[”’」』）】]*|\.(?=\s)', excerpt))
    return excerpt[:endings[-1].end()] if endings else ""


def _dedup_bio_text(text: str, limit: int = 360) -> str:
    lines = []
    seen = set()
    for raw in text.splitlines():
        s = raw.strip()
        if not s or is_author_bio_title(s):
            continue
        key = re.sub(r"[\s\W_]+", "", s)[:24]
        if key and key in seen:
            continue
        seen.add(key)
        lines.append(s)
    joined = " ".join(lines)
    return _source_excerpt(joined, limit)


def _book_author_bio(context: dict) -> str:
    author = _identity_text(_clean_author_name(context["author"]))
    bio = _dedup_bio_text(context.get("author_bio_text") or "")
    if not author or author == "未知作者" or not _identity_text(bio).startswith(author):
        return ""
    rest = _identity_text(bio)[len(author):]
    if not re.match(r"(?:$|[\s,、:。(]|是|为|于|出?生于|自从|曾|现任|原名|笔名)", rest):
        return ""
    return bio


def _build_deterministic_intros(
    context: dict,
    wiki_info: dict,
    author_gender: AuthorGender,
) -> dict:
    title = _clean_book_title(context["title"])
    raw_author = context["author"] or "未知作者"
    author_paras: list[str] = []
    if raw_author != "未知作者":
        author_paras.append(f"{raw_author}是《{title}》的作者。")
    bio_text = context.get("author_bio_text") or ""
    wiki_summaries = wiki_info.get("summaries") or []
    if bio_text:
        author_paras.append(bio_text)
    elif wiki_summaries:
        clean_wiki = re.sub(r"^\[[^\]]+\]\s*", "", wiki_summaries[0])
        if excerpt := _source_excerpt(clean_wiki, 340):
            author_paras.append(f"据公开百科资料记载：{excerpt}")

    overview_paras = [f"接下来为您朗读《{title}》。"]
    synopsis = _source_excerpt(context.get("synopsis_text") or "", 500)
    if synopsis:
        overview_paras.append(f"下面是本书的内容简介。{synopsis}")
    elif chapters := context.get("chapters"):
        overview_paras.append(f"正文共{len(chapters)}个部分。")

    return {
        "author_gender": author_gender,
        "author_paragraphs": author_paras,
        "overview_title": f"全书概览：《{title}》",
        "overview_paragraphs": overview_paras,
    }


def generate_book_intros(
    book_dir: Path,
    epub_path: Optional[Path] = None,
    author_gender: AuthorGender = "unknown",
    ref_lang: str = "",
    llm_base_url: str = "",
    llm_api_key: str = "",
    llm_model: str = "",
    force: bool = False,
) -> tuple[Path, Path, list[str]]:
    """为书籍生成或更新 scripts/author_intro.json 与 scripts/book_overview.json。"""
    scripts_dir = book_dir / "scripts"
    scripts_dir.mkdir(parents=True, exist_ok=True)
    author_path = scripts_dir / "author_intro.json"
    overview_path = scripts_dir / "book_overview.json"

    if epub_path is not None and epub_path.suffix.lower() == ".epub" and epub_path.exists():
        context = extract_epub_context(epub_path)
    else:
        context = _collect_context_from_book_dir(book_dir)

    update_author = force or not author_path.exists()
    if not update_author:
        existing = json.loads(author_path.read_text(encoding="utf-8"))
        saved_author = existing.get("author")
        if saved_author:
            update_author = saved_author != context["author"]
        else:
            update_author = any(
                isinstance(source, str) and source.endswith(_LEGACY_SOURCE_SUFFIX)
                for source in existing.get("sources") or []
            )
    update_overview = force or not overview_path.exists()
    if not update_author and not update_overview:
        print(t("intro.skip_existing", name=book_dir.name), flush=True)
        return author_path, overview_path, []

    context["author_bio_text"] = _book_author_bio(context)
    wiki_info: dict = {}
    if context["author_bio_text"]:
        print(t("intro.using_book_bio", title=context["title"]), flush=True)
    elif update_author:
        print(t("intro.checking_public_bio", title=context["title"], author=context["author"]), flush=True)
        wiki_info = fetch_wikipedia_author_info(context["author"], context["title"])
        if not wiki_info["summaries"]:
            print(t("intro.no_verified_bio"), flush=True)
    sources: list[str] = list(wiki_info.get("sources") or [])
    if context.get("author_bio_text"):
        sources.append(f"《{context['title']}》随书作者介绍")
    if context.get("preface_text"):
        sources.append(f"《{context['title']}》随书序文")
    if context.get("afterword_text"):
        sources.append(f"《{context['title']}》随书后记")

    generated = None
    if llm_base_url.strip() and llm_model.strip():
        print(t("intro.calling_llm", model=llm_model.strip()), flush=True)
        generated = _call_openai_compatible_llm(
            base_url=llm_base_url,
            api_key=llm_api_key,
            model=llm_model,
            context=context,
            wiki_info=wiki_info,
            author_gender=author_gender,
        )

    fallback = _build_deterministic_intros(context, wiki_info, author_gender)
    generated = generated or {}
    clean_author = _clean_author_name(context["author"]) or context["author"]
    author_title = f"作者简介：{clean_author}"
    author_content = generated
    if generated.get("author_intro_title") != author_title or not (
        context["author_bio_text"] or wiki_info.get("summaries")
    ):
        author_content = fallback

    def paragraphs_from(draft: dict, key: str) -> list[str]:
        paragraphs = draft.get(key)
        if isinstance(paragraphs, list) and paragraphs and all(
            isinstance(p, str) and p.strip() for p in paragraphs
        ):
            return [p.strip() for p in paragraphs]
        return fallback[key]

    resolved_gender = author_content.get("author_gender")
    if resolved_gender not in ("male", "female", "unknown"):
        resolved_gender = author_gender
    if author_gender != "unknown":
        resolved_gender = author_gender

    overview_title = fallback["overview_title"]

    author_doc = {
        "title": author_title,
        "author": context["author"],
        "author_gender": resolved_gender,
        "ref_lang": ref_lang.strip(),
        "sources": sources,
        "paragraphs": [{"kind": "heading", "text": f"导读一 {author_title}"}]
        + [{"kind": "body", "text": p} for p in paragraphs_from(author_content, "author_paragraphs")],
    }

    overview_doc = {
        "title": overview_title,
        "paragraphs": [{"kind": "heading", "text": f"导读二 {overview_title}"}]
        + [{"kind": "body", "text": p} for p in paragraphs_from(generated, "overview_paragraphs")],
    }

    written = []
    if update_author:
        write_json_atomically(author_path, author_doc)
        written.append(author_path.name)
    if update_overview:
        write_json_atomically(overview_path, overview_doc)
        written.append(overview_path.name)
    print(t("intro.written", files=", ".join(written)), flush=True)
    return author_path, overview_path, sources
