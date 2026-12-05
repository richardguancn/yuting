from __future__ import annotations

import base64
import binascii
import posixpath
import re
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path
from typing import Callable, Optional
from urllib.parse import unquote, urlsplit
import warnings

from bs4 import BeautifulSoup, Tag, XMLParsedAsHTMLWarning

warnings.filterwarnings("ignore", category=XMLParsedAsHTMLWarning)

from .book_images import rasterize_svg, save_book_image
from .models import ChapterKind, ParsedChapter, ParsedParagraph

SKIP_CHAPTER_KEYWORDS = (
    "扉页",
    "版权",
    "目录",
    "参考文献",
    "作者简介",
    "封底",
    "封面",
    "致谢词页",
)


def _clean_text(s: str) -> str:
    s = s.replace("\u00a0", " ").replace("\u3000", " ")
    s = re.sub(r"\s+", " ", s).strip()
    return s


def _strip_footnotes_in_node(node: Tag) -> str:
    """在不修改原 soup 的前提下提取正文文本，并剔除上标脚注 [1] 链接。"""
    clone = BeautifulSoup(str(node), "lxml")
    for sup in clone.find_all("sup"):
        sup.decompose()
    for a in clone.find_all("a"):
        href = a.get("href", "")
        txt = _clean_text(a.get_text())
        if "#zhu" in href or re.fullmatch(r"[\[［]?\d+[\]］]?", txt):
            a.decompose()
    return _clean_text(clone.get_text())


def _is_footnote_paragraph(tag: Tag, text: str) -> bool:
    classes = tag.get("class") or []
    if any(c in ("fnote", "footnote", "note") for c in classes):
        return True
    if tag.find("a", id=re.compile(r"^zhu\d+")):
        return True
    if re.match(r"^[\[［]\d+[\]］]\s*", text):
        return True
    return False


_TEXT_BLOCKS = {"h1", "h2", "h3", "p", "blockquote", "figcaption"}
_IMAGE_ELEMENTS = {"img", "image", "svg:image"}
_IMAGE_TYPES = {
    "image/png": "png", "image/jpeg": "jpg", "image/gif": "gif", "image/webp": "webp",
    "image/bmp": "bmp", "image/tiff": "tiff", "image/heic": "heic", "image/svg+xml": "svg",
}
_IMAGE_EXTENSIONS = set(_IMAGE_TYPES.values()) | {"jpeg", "tif"}
_MAX_IMAGE_BYTES = 32 * 1024 * 1024


def _import_epub_image(zf: zipfile.ZipFile, document: str, source: str, book_dir: Path, helper: Path | None) -> str | None:
    if source.startswith("data:"):
        header, _, encoded = source.partition(",")
        media, _, encoding = header[5:].partition(";")
        extension = _IMAGE_TYPES.get(media.lower())
        if not extension or encoding.lower() != "base64" or len(encoded) > _MAX_IMAGE_BYTES * 4 // 3 + 4:
            return None
        try:
            content = base64.b64decode(encoded, validate=True)
        except (ValueError, binascii.Error):
            return None
    else:
        try:
            url = urlsplit(source)
        except ValueError:
            return None
        if url.scheme or url.netloc or not url.path:
            return None
        path = unquote(url.path)
        member = posixpath.normpath(path.lstrip("/") if path.startswith("/") else posixpath.join(posixpath.dirname(document), path))
        if member == ".." or member.startswith("../"):
            return None
        extension = Path(member).suffix.lower().lstrip(".")
        if extension not in _IMAGE_EXTENSIONS:
            return None
        try:
            info = zf.getinfo(member)
        except KeyError:
            return None
        if info.file_size > _MAX_IMAGE_BYTES or info.is_dir():
            return None
        content = zf.read(info)
    if extension == "svg" and content:
        content, extension = rasterize_svg(content, helper), "png"
    return save_book_image(book_dir, content, extension) if content else None


def _extract_paragraphs_from_html(
    html_bytes: bytes, save_image: Callable[[str], str | None] | None = None
) -> list[ParsedParagraph]:
    soup = BeautifulSoup(html_bytes.decode("utf-8", errors="ignore"), "lxml")
    body = soup.body or soup
    paragraphs: list[ParsedParagraph] = []

    for tag in body.find_all(list(_TEXT_BLOCKS | _IMAGE_ELEMENTS)):
        if tag.name in _IMAGE_ELEMENTS:
            if save_image is None or tag.find_parent(["sup", "script", "style", "noscript"]):
                continue
            if any(_is_footnote_paragraph(parent, "") for parent in tag.parents if parent.name in _TEXT_BLOCKS):
                continue
            source = tag.get("src") or tag.get("href") or tag.get("xlink:href")
            if source and (image_file := save_image(source.strip())):
                alt = _clean_text(tag.get("alt") or tag.get("aria-label") or tag.get("title") or "")
                paragraphs.append(ParsedParagraph("body", "", read_aloud=False, image_file=image_file, image_alt=alt))
            continue

        # 延用原阅读段落的边界，插入的图像有独立编号，已经合成的旧句子可继续使用。
        if tag.name == "p" and tag.parent and tag.parent.name == "blockquote":
            continue
        if tag.name == "figcaption" and (save_image is None or tag.find(list(_TEXT_BLOCKS))):
            continue
        raw_text = _clean_text(tag.get_text())
        if not raw_text or _is_footnote_paragraph(tag, raw_text):
            continue
        cleaned = _strip_footnotes_in_node(tag)
        if not cleaned:
            continue

        classes = tag.get("class") or []
        if tag.name == "h1":
            kind = "heading"
        elif tag.name in ("h2", "h3"):
            kind = "subheading"
        elif tag.name == "blockquote" or "ziti3" in classes:
            kind = "quote"
        else:
            kind = "body"

        paragraphs.append(ParsedParagraph(kind=kind, text=cleaned, read_aloud=tag.name != "figcaption"))
    return paragraphs


def _infer_chapter_kind(title: str) -> ChapterKind:
    if "前言" in title or "序" in title or "导言" in title:
        return "preface"
    if "后记" in title or "结语" in title or "尾声" in title:
        return "epilogue"
    return "chapter"


def _should_skip_title(title: str) -> bool:
    return any(kw in title for kw in SKIP_CHAPTER_KEYWORDS)


def is_author_bio_title(title: str) -> bool:
    return title.strip(" ：:").casefold() in {
        "作者简介", "作者介绍", "关于作者", "作家简介", "作家介绍", "关于作家",
        "著者简介", "著者介绍", "关于著者",
        "about the author", "author biography", "author bio",
    }


def is_book_synopsis_title(title: str) -> bool:
    return title.strip(" ：:").casefold() in {
        "内容简介", "内容提要", "本书简介", "图书简介", "作品简介",
        "about the book", "book description", "synopsis",
    }


def is_intro_context_chapter(title: str, kind: ChapterKind) -> bool:
    return (
        kind == "chapter"
        and not _should_skip_title(title)
        and not is_author_bio_title(title)
        and not is_book_synopsis_title(title)
        and title.strip(" ：:") not in {"关于插画家", "绘者的话", "关于译者", "译者简介"}
    )


def _read_spine_and_toc(
    zf: zipfile.ZipFile, opf_root: ET.Element, resolve_zip_path: Callable[[str], str],
) -> tuple[list[str], list[tuple[str, str]]]:
    items = opf_root.findall(".//{*}manifest/{*}item")
    manifest = {item.get("id", ""): resolve_zip_path(item.get("href", "")) for item in items}
    spine = opf_root.find(".//{*}spine")
    if spine is None:
        return [], []

    names = set(zf.namelist())
    spine_files = [manifest.get(ref.get("idref", ""), "") for ref in spine.findall("{*}itemref")]
    spine_files = [path for path in spine_files if path in names]
    spine_paths = set(spine_files)

    # 合集可能还附有各分册原来的 NCX，优先使用主书阅读顺序指定的目录。
    toc_id = spine.get("toc")
    toc_candidates = [manifest[toc_id]] if toc_id in manifest else []
    toc_candidates.extend(
        manifest[item.get("id", "")] for item in items
        if item.get("media-type") == "application/x-dtbncx+xml"
    )
    if not toc_id and not toc_candidates:
        toc_candidates = [
            manifest[item.get("id", "")] for item in items
            if item.get("href", "").lower().endswith(".ncx")
        ]
    for toc_path in dict.fromkeys(toc_candidates):
        if toc_path not in names:
            continue
        try:
            toc_root = ET.fromstring(zf.read(toc_path))
        except ET.ParseError:
            continue
        entries: list[tuple[str, str]] = []
        for point in toc_root.findall("{*}navMap/{*}navPoint"):
            label = _clean_text(point.findtext("{*}navLabel/{*}text", default=""))
            content = point.find("{*}content")
            href = content.get("src", "") if content is not None else ""
            if not label or not href:
                continue
            relative_path = unquote(href.split("#", 1)[0])
            path = posixpath.normpath(posixpath.join(posixpath.dirname(toc_path), relative_path))
            if path not in spine_paths:
                path = resolve_zip_path(href)
            if path in spine_paths:
                entries.append((label, path))
        if entries:
            return spine_files, entries
    return spine_files, []


def parse_epub(
    epub_path: Path, cover_out_path: Optional[Path] = None, book_dir: Optional[Path] = None,
    native_helper: Optional[Path] = None,
) -> tuple[str, str, Optional[str], list[ParsedChapter]]:
    """解析 EPUB 的 OPF 元数据、封面与一级章节结构。"""
    with zipfile.ZipFile(epub_path) as zf:
        names = set(zf.namelist())
        container_xml = zf.read("META-INF/container.xml")
        c_root = ET.fromstring(container_xml)
        opf_rel = c_root.find(".//{*}rootfile").attrib["full-path"]
        opf_dir = str(Path(opf_rel).parent)
        if opf_dir == ".":
            opf_dir = ""

        def resolve_zip_path(rel: str) -> str:
            rel_clean = unquote(rel.split("#", 1)[0])
            candidate = posixpath.normpath(posixpath.join(opf_dir, rel_clean))
            return candidate if candidate in names else rel_clean

        opf_root = ET.fromstring(zf.read(opf_rel))
        title_el = opf_root.find(".//{http://purl.org/dc/elements/1.1/}title")
        creator_el = opf_root.find(".//{http://purl.org/dc/elements/1.1/}creator")
        book_title = _clean_text(title_el.text) if title_el is not None and title_el.text else epub_path.stem
        book_author = _clean_text(creator_el.text) if creator_el is not None and creator_el.text else "未知作者"

        # 导出封面
        cover_filename: Optional[str] = None
        if cover_out_path is not None:
            for item in opf_root.findall(".//{*}manifest/{*}item"):
                item_id = (item.attrib.get("id") or "").lower()
                props = (item.attrib.get("properties") or "").lower()
                media = (item.attrib.get("media-type") or "").lower()
                href = item.attrib.get("href") or ""
                if ("cover" in item_id or "cover-image" in props or "cover" in href.lower()) and media.startswith("image/"):
                    z_cover = resolve_zip_path(href)
                    if z_cover in names:
                        ext = Path(z_cover).suffix or ".jpeg"
                        cover_filename = f"cover{ext}"
                        cover_out_path.parent.mkdir(parents=True, exist_ok=True)
                        (cover_out_path.parent / cover_filename).write_bytes(zf.read(z_cover))
                        break

        spine_files, top_entries = _read_spine_and_toc(zf, opf_root, resolve_zip_path)
        if not top_entries:
            # 目录不可用时，按电子书声明的阅读顺序导入。
            top_entries = [(f"第{idx+1}部分", path) for idx, path in enumerate(spine_files)]

        # 计算每个一级章节覆盖的 spine_files 区间
        spine_index = {path: idx for idx, path in enumerate(spine_files)}
        chapters: list[ParsedChapter] = []

        saved_images: dict[tuple[str, str], str | None] = {}

        def save_image(document: str, source: str) -> str | None:
            key = (posixpath.dirname(document), source)
            if key not in saved_images:
                saved_images[key] = _import_epub_image(zf, document, source, book_dir, native_helper) if book_dir else None
            return saved_images[key]

        chapter_seq = 0
        used_ids: set[str] = set()
        for idx, (lbl, start_src) in enumerate(top_entries):
            if _should_skip_title(lbl):
                continue
            s_i = spine_index[start_src]
            e_i = spine_index[top_entries[idx + 1][1]] if idx + 1 < len(top_entries) else len(spine_files)

            merged_paragraphs: list[ParsedParagraph] = []
            for f_path in spine_files[s_i:e_i]:
                image_loader = (lambda source, document=f_path: save_image(document, source)) if book_dir is not None else None
                merged_paragraphs.extend(_extract_paragraphs_from_html(zf.read(f_path), image_loader))

            if not merged_paragraphs:
                continue

            kind = _infer_chapter_kind(lbl)
            if kind == "preface":
                base_cid = "02_preface"
            elif kind == "epilogue":
                base_cid = f"{chapter_seq + 3:02d}_epilogue"
            else:
                chapter_seq += 1
                base_cid = f"{chapter_seq + 2:02d}_ch{chapter_seq:02d}"

            cid = base_cid
            if cid in used_ids:
                suffix = 2
                while f"{base_cid}_{suffix}" in used_ids:
                    suffix += 1
                cid = f"{base_cid}_{suffix}"
            used_ids.add(cid)

            chapters.append(
                ParsedChapter(
                    id=cid,
                    index=len(chapters),
                    title=lbl,
                    kind=kind,
                    paragraphs=merged_paragraphs,
                )
            )

        return book_title, book_author, cover_filename, chapters


def extract_epub_context(epub_path: Path) -> dict:
    """从 EPUB 中提取作者简介、前言/译序全文摘录及各章节开篇导语，用于生成导读。"""
    context: dict = {
        "title": epub_path.stem,
        "author": "未知作者",
        "author_bio_text": "",
        "synopsis_text": "",
        "preface_text": "",
        "afterword_text": "",
        "chapters": [],
    }
    if not epub_path.exists():
        return context

    with zipfile.ZipFile(epub_path) as zf:
        names = set(zf.namelist())
        container_xml = zf.read("META-INF/container.xml")
        c_root = ET.fromstring(container_xml)
        opf_rel = c_root.find(".//{*}rootfile").attrib["full-path"]
        opf_dir = str(Path(opf_rel).parent)
        if opf_dir == ".":
            opf_dir = ""

        def resolve_zip_path(rel: str) -> str:
            rel_clean = unquote(rel.split("#", 1)[0])
            candidate = posixpath.normpath(posixpath.join(opf_dir, rel_clean))
            return candidate if candidate in names else rel_clean

        opf_root = ET.fromstring(zf.read(opf_rel))
        title_el = opf_root.find(".//{http://purl.org/dc/elements/1.1/}title")
        creator_el = opf_root.find(".//{http://purl.org/dc/elements/1.1/}creator")
        if title_el is not None and title_el.text:
            context["title"] = _clean_text(title_el.text)
        if creator_el is not None and creator_el.text:
            context["author"] = _clean_text(creator_el.text)

        spine_files, top_entries = _read_spine_and_toc(zf, opf_root, resolve_zip_path)
        spine_index = {path: idx for idx, path in enumerate(spine_files)}

        bio_chunks: list[str] = []
        synopsis_chunks: list[str] = []
        preface_chunks: list[str] = []
        afterword_chunks: list[str] = []
        chapter_summaries: list[dict] = []

        for idx, (lbl, start_src) in enumerate(top_entries):
            s_i = spine_index[start_src]
            e_i = spine_index[top_entries[idx + 1][1]] if idx + 1 < len(top_entries) else len(spine_files)
            paras: list[ParsedParagraph] = []
            for f_path in spine_files[s_i:e_i]:
                paras.extend(_extract_paragraphs_from_html(zf.read(f_path)))
            if not paras:
                continue

            kind = _infer_chapter_kind(lbl)
            body = [p.text for p in paras if p.text and p.kind != "heading" and p.text != lbl]
            if is_author_bio_title(lbl):
                bio_chunks.extend(body[:8])
            elif is_book_synopsis_title(lbl):
                synopsis_chunks.extend(body[:6])
            elif kind == "preface":
                preface_chunks.append(f"【{lbl}】\n" + "\n".join(body[:10]))
            elif kind == "epilogue" and "后记" in lbl:
                afterword_chunks.append(f"【{lbl}】\n" + "\n".join(body[:12]))
            elif is_intro_context_chapter(lbl, kind):
                lead = " ".join(body[:4])
                chapter_summaries.append({"title": lbl, "lead": lead})

        # 目录未列出作者页时，只接受以作者简介为标题的书前页面。
        if not bio_chunks:
            for f_path in spine_files[:4]:
                paras = _extract_paragraphs_from_html(zf.read(f_path))
                if paras and is_author_bio_title(paras[0].text):
                    bio_chunks.append("\n".join(p.text for p in paras[1:]))
                    break

        context["author_bio_text"] = "\n".join(bio_chunks)
        context["synopsis_text"] = "\n\n".join(synopsis_chunks)
        context["preface_text"] = "\n\n".join(preface_chunks)
        context["afterword_text"] = "\n\n".join(afterword_chunks)
        context["chapters"] = chapter_summaries

    return context
