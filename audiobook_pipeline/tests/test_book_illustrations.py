import base64
import json
from pathlib import Path
import tempfile
import unittest
import zipfile

from audiobook.epub_parser import extract_epub_context
from audiobook.models import VoiceProfile
from audiobook.pipeline import parse_book_to_alignments, restore_epub_illustrations, verify_book_package


_PIXEL = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aD8YAAAAASUVORK5CYII=")


def write_epub(path, include_images):
    figure = '''<figure><img src="../Images/picture%20one.png" alt="测试插图" />
        <figcaption>原书图注。</figcaption></figure>
        <img src="../Images/picture%20one.png" />''' if include_images else ""
    with zipfile.ZipFile(path, "w") as epub:
        epub.writestr("META-INF/container.xml", '<container><rootfile full-path="OPS/book.opf"/></container>')
        epub.writestr("OPS/book.opf", '''<package>
            <manifest><item id="page" href="Text/chapter.xhtml" /></manifest>
            <spine><itemref idref="page" /></spine>
            </package>''')
        epub.writestr("OPS/Text/chapter.xhtml", f"<p>第一段。</p>{figure}<p>最后一段。</p>")
        epub.writestr("OPS/Images/picture one.png", _PIXEL)


class BookIllustrationTests(unittest.TestCase):
    def test_epub_collection_uses_main_toc_or_falls_back_to_reading_order(self):
        for toc_target, chapter_title in [
            ("../Text/chapter.xhtml#start", "第一章"),
            ("../Text/missing.xhtml", "第1部分"),
        ]:
            with self.subTest(toc_target=toc_target), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                source, book = root / "sample.epub", root / "book"
                with zipfile.ZipFile(source, "w") as epub:
                    epub.writestr("META-INF/container.xml", '<container><rootfile full-path="OPS/book.opf"/></container>')
                    epub.writestr("OPS/book.opf", '''<package>
                        <manifest>
                            <item id="main" href="Navigation/main.ncx" media-type="application/x-dtbncx+xml"/>
                            <item id="page" href="Text/chapter.xhtml"/>
                            <item id="old" href="Volume/toc.ncx" media-type="origtocncx/xml"/>
                        </manifest>
                        <spine toc="main"><itemref idref="page"/></spine>
                        </package>''')
                    toc = '''<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><navMap><navPoint>
                        <navLabel><text>{title}</text></navLabel><content src="{target}"/>
                        </navPoint></navMap></ncx>'''
                    epub.writestr("OPS/Navigation/main.ncx", toc.format(title="第一章", target=toc_target))
                    epub.writestr("OPS/Volume/toc.ncx", toc.format(title="分册旧目录", target="Text/chapter.xhtml"))
                    epub.writestr("OPS/Text/chapter.xhtml", '<p id="start">正文。</p><img src="../Images/picture.png"/>')
                    epub.writestr("OPS/Images/picture.png", _PIXEL)

                manifest = parse_book_to_alignments(source, book, voice_profile=VoiceProfile("test", "test", "custom_voice"))
                self.assertEqual([chapter.title for chapter in manifest.chapters], [chapter_title])
                alignment = json.loads((book / manifest.chapters[0].alignment_file).read_text())
                self.assertEqual(alignment["paragraphs"][0]["display_text"], "正文。")
                self.assertEqual((book / alignment["paragraphs"][1]["image_file"]).read_bytes(), _PIXEL)
                expected = [{"title": "第一章", "lead": "正文。"}] if chapter_title == "第一章" else []
                self.assertEqual(extract_epub_context(source)["chapters"], expected)

    def test_epub_illustrations_keep_order_and_share_identical_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, book = root / "sample.epub", root / "book"
            write_epub(source, include_images=True)
            parse_book_to_alignments(source, book, voice_profile=VoiceProfile("test", "test", "custom_voice"))
            alignment = json.loads((book / "alignments/03_ch01.json").read_text())
            paragraphs = alignment["paragraphs"]
            self.assertEqual([p["id"] for p in paragraphs], ["p0001", "image0001", "caption0001", "image0002", "p0002"])
            self.assertEqual(paragraphs[1]["image_alt"], "测试插图")
            self.assertEqual(paragraphs[1]["image_file"], paragraphs[3]["image_file"])
            self.assertEqual((book / paragraphs[1]["image_file"]).read_bytes(), _PIXEL)
            self.assertEqual(paragraphs[1]["sentences"], [])
            self.assertEqual(paragraphs[2]["sentences"], [])
            self.assertEqual(verify_book_package(book, require_audio=False), [])

    def test_restoring_images_preserves_audio_and_existing_timeline(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, book = root / "sample.epub", root / "book"
            write_epub(source, include_images=False)
            parse_book_to_alignments(source, book, voice_profile=VoiceProfile("test", "test", "custom_voice"))
            align = book / "alignments/03_ch01.json"
            original = json.loads(align.read_text())
            original["duration_ms"] = 1800
            original["paragraphs"][0]["sentences"][0]["end_ms"] = 700
            original["paragraphs"][1]["sentences"][0].update(start_ms=850, end_ms=1800)
            align.write_text(json.dumps(original))
            audio = book / "chapters/03_ch01.m4a"
            audio.parent.mkdir()
            audio.write_bytes(b"existing audio")
            manifest = (book / "book.json").read_bytes()

            write_epub(source, include_images=True)
            self.assertEqual(restore_epub_illustrations(source, book), 2)
            restored = json.loads(align.read_text())
            self.assertEqual(restored["duration_ms"], 1800)
            self.assertEqual([p for p in restored["paragraphs"] if p["id"].startswith("p")], original["paragraphs"])
            self.assertEqual(audio.read_bytes(), b"existing audio")
            self.assertEqual((book / "book.json").read_bytes(), manifest)

            self.assertEqual(restore_epub_illustrations(source, book), 2)
            self.assertEqual(json.loads(align.read_text()), restored)
