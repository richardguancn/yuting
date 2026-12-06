from contextlib import redirect_stdout
import importlib.util
from io import StringIO
import json
import os
from pathlib import Path
import re
import tempfile
import unittest
from unittest.mock import patch

from audiobook.i18n import SUPPORTED_LANGUAGES, emit_event, get_language, normalize_language, t
from audiobook.preview import write_preview_html


class I18nTests(unittest.TestCase):
    def test_all_locales_have_complete_translations_and_matching_placeholders(self):
        locales_path = Path(__file__).resolve().parents[1] / "src" / "audiobook" / "locales.json"
        catalog = json.loads(locales_path.read_text(encoding="utf-8"))
        self.assertGreater(len(catalog), 50)
        fmt_re = re.compile(r"\{([a-zA-Z0-9_]+)(?::[^}]*)?\}")

        for key, translations in catalog.items():
            self.assertEqual(set(translations.keys()), set(SUPPORTED_LANGUAGES), msg=key)
            base_fields = sorted(fmt_re.findall(translations["zh-Hans"]))
            for lang in SUPPORTED_LANGUAGES:
                text = translations[lang]
                self.assertTrue(text.strip(), msg=f"{key} [{lang}] empty")
                self.assertEqual(sorted(fmt_re.findall(text)), base_fields, msg=f"{key} [{lang}]")

    def test_language_normalization_and_fallbacks(self):
        with patch.dict(os.environ, {}, clear=True):
            self.assertEqual(get_language(), "zh-Hans")
            self.assertEqual(t("cli.chapters_already_done"), "所选章节已完成。")

        self.assertEqual(normalize_language("zh-TW"), "zh-Hant")
        self.assertEqual(normalize_language("zh_HK"), "zh-Hant")
        self.assertEqual(normalize_language("zh-CN"), "zh-Hans")
        self.assertEqual(normalize_language("pt-PT"), "pt-BR")
        self.assertEqual(normalize_language("ja-JP"), "ja")
        self.assertEqual(normalize_language("ru-RU"), "en")

        with patch.dict(os.environ, {"YUTING_LANG": "en"}):
            self.assertEqual(t("cli.chapter_start", cid="03_ch01"), "=== Starting chapter synthesis: 03_ch01 ===")
        with patch.dict(os.environ, {"YUTING_LANG": "ja"}):
            self.assertIn("03_ch01", t("cli.chapter_start", cid="03_ch01"))

    def test_emit_event_respects_env_flag(self):
        buf = StringIO()
        with patch.dict(os.environ, {}, clear=True), redirect_stdout(buf):
            emit_event("chapter_start", chapter_id="ch01")
        self.assertEqual(buf.getvalue(), "")

        buf = StringIO()
        with patch.dict(os.environ, {"YUTING_EVENTS": "1"}), redirect_stdout(buf):
            emit_event("chapter_start", chapter_id="ch01")
        line = buf.getvalue().strip()
        self.assertTrue(line.startswith("@@YUTING_EVENT:"))
        payload = json.loads(line.removeprefix("@@YUTING_EVENT:"))
        self.assertEqual(payload, {"event": "chapter_start", "chapter_id": "ch01"})

    def test_preview_html_localized(self):
        cjk_re = re.compile(r"[\u4e00-\u9fff]")
        with tempfile.TemporaryDirectory() as tmp:
            book_dir = Path(tmp)
            samples_dir = book_dir / "voice_samples"
            samples_dir.mkdir()
            (samples_dir / "sample_01_cloned_author.m4a").write_bytes(b"")
            (samples_dir / "preset_uncle_fu.m4a").write_bytes(b"")

            with patch.dict(os.environ, {}, clear=True):
                out_zh = write_preview_html(book_dir)
                html_zh = out_zh.read_text(encoding="utf-8")
                self.assertIn('<html lang="zh-Hans">', html_zh)
                self.assertIn("<title>有声书边听边看预览</title>", html_zh)
                self.assertIn("作者原声试听", html_zh)
                self.assertIn("沉稳学者男声", html_zh)

            with patch.dict(os.environ, {"YUTING_LANG": "en"}):
                out_en = write_preview_html(book_dir)
                html_en = out_en.read_text(encoding="utf-8")
                self.assertIn('<html lang="en">', html_en)
                self.assertIn("<title>Audiobook Listen &amp; Read Preview</title>", html_en)
                self.assertIn("Auto-scroll", html_en)
                self.assertIn("Author Voice Sample", html_en)
                self.assertIn("Calm Male Narrator", html_en)
                self.assertIsNone(cjk_re.search(html_en), msg="English preview HTML leaked CJK text")

    def test_cosyvoice_worker_t(self):
        worker_path = Path(__file__).resolve().parents[1] / "src" / "audiobook" / "tts" / "cosyvoice_worker.py"
        spec = importlib.util.spec_from_file_location("test_cosyvoice_worker", worker_path)
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)

        with patch.dict(os.environ, {"YUTING_LANG": "en"}):
            self.assertEqual(module._t("cosyvoice.loading"), "Loading CosyVoice 3 RL…")
        with patch.dict(os.environ, {"YUTING_LANG": "ja"}):
            self.assertEqual(module._t("cosyvoice.loading"), "CosyVoice 3 RL を読み込み中…")
        with patch.dict(os.environ, {}, clear=True):
            self.assertEqual(module._t("cosyvoice.loading"), "正在加载 CosyVoice 3 RL…")
