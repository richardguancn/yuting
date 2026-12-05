import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.parse import unquote

from audiobook.intro_generator import fetch_wikipedia_author_info, generate_book_intros


class AuthorIntroTests(unittest.TestCase):
    def test_wikipedia_requires_matching_person_and_book(self):
        pages = {
            "刘心武": {"extract": "刘心武是中国当代作家。"},
            "刘海栖_(同名)": {"extract": "刘海栖是作家，著有《别的书》。"},
            "刘海栖": {"extract": "刘海栖是儿童文学作家，著有《有鸽子的夏天》。"},
        }

        def get_page(url):
            if "/w/api.php?" in url:
                return {"query": {"search": [{"title": name.replace("_", " ")} for name in pages]}}
            return pages[unquote(url.rsplit("/", 1)[-1])]

        with patch("audiobook.intro_generator._http_get_json", side_effect=get_page):
            self.assertEqual(fetch_wikipedia_author_info("刘海栖", "有鸽子的夏天")["summaries"], [
                "[zh.wikipedia: 刘海栖] 刘海栖是儿童文学作家，著有《有鸽子的夏天》。",
            ])
            pages["刘海栖"]["title"] = "另一位作家"
            self.assertEqual(fetch_wikipedia_author_info("刘海栖", "有鸽子的夏天")["summaries"], [])

    def test_legacy_intro_regenerates_from_book_without_overwriting_overview(self):
        with tempfile.TemporaryDirectory() as work:
            book = Path(work)
            scripts = book / "scripts"
            scripts.mkdir()
            author = scripts / "author_intro.json"
            overview = scripts / "book_overview.json"
            author.write_text(json.dumps({
                "sources": ["《有鸽子的夏天》随书前言、目录及导语原文"],
                "paragraphs": [{"kind": "body", "text": "刘心武是中国当代作家。"}],
            }), encoding="utf-8")
            overview.write_text('{"title":"自订概览"}', encoding="utf-8")
            context = {
                "title": "有鸽子的夏天",
                "author": "刘海栖",
                "author_bio_text": "关于作家\n刘海栖，山东海阳人，生于武汉。",
                "preface_text": "【序】\n赵霞\n当你翻开这本书，你将同时翻开的，是五十多年前的一段时光。",
            }
            with (
                patch("audiobook.intro_generator._collect_context_from_book_dir", return_value=context),
                patch("audiobook.intro_generator.fetch_wikipedia_author_info") as search,
            ):
                generate_book_intros(book)
                generate_book_intros(book)

            search.assert_not_called()
            result = author.read_text(encoding="utf-8")
            self.assertIn("刘海栖，山东海阳人", result)
            self.assertNotIn("当你翻开这本书", result)
            self.assertNotIn("刘心武", result)
            self.assertEqual(overview.read_text(encoding="utf-8"), '{"title":"自订概览"}')

    def test_overview_uses_synopsis_and_excludes_front_matter_from_chapter_count(self):
        with tempfile.TemporaryDirectory() as work:
            book = Path(work)
            alignments = book / "alignments"
            alignments.mkdir()
            chapters = []
            for number, (title, body) in enumerate([
                ("关于作家", "刘海栖，山东海阳人。"),
                ("内容简介", "海子终于有了自己的鸽子。" + "截断的句子" * 100),
                ("第一章", "章节开头不能冒充概览。"),
                ("第二章", "另一个章节的开头。"),
            ]):
                filename = f"alignments/{number}.json"
                (book / filename).write_text(json.dumps({
                    "paragraphs": [{"kind": "body", "display_text": body}],
                }), encoding="utf-8")
                chapters.append({"id": str(number), "title": title, "alignment_file": filename})
            manifest = book / "book.json"
            manifest.write_text(json.dumps({
                "title": "有鸽子的夏天", "author": "刘海栖", "chapters": chapters,
            }), encoding="utf-8")
            author, overview, _ = generate_book_intros(book)
            self.assertIn("刘海栖，山东海阳人。", author.read_text(encoding="utf-8"))
            overview_text = overview.read_text(encoding="utf-8")
            self.assertIn("海子终于有了自己的鸽子。", overview_text)
            for unexpected in ("截断的句子", "章节开头", "关于作家", "刘海栖，山东海阳人。"):
                self.assertNotIn(unexpected, overview_text)

            (alignments / "1.json").unlink()
            generate_book_intros(book, force=True)
            self.assertIn("正文共2个部分。", overview.read_text(encoding="utf-8"))
