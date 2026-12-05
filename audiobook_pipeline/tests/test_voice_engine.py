from contextlib import redirect_stdout
from io import StringIO
import json
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import numpy as np

from audiobook.cli import main
from audiobook.preset_voices import CHILD_VOICE_REFERENCES
from audiobook.reading_text import READING_TEXT_VERSION
from audiobook.server import scan_audiobooks
from audiobook.tts.base import SynthesisResult
from audiobook.tts.cosyvoice import COSYVOICE_MODEL_ID
from audiobook.tts.mlx_qwen import DEFAULT_VOICE_CLONE_MODEL
from audiobook.voice_resolver import resolve_book_voice


class VoiceEngineTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "需要音频工具")
    def test_new_voice_preserves_original_audio_and_alignment_and_can_resume(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            book = root / "test-book"
            (book / "alignments").mkdir(parents=True)
            manifest_file = book / "book.json"
            chapter = {
                "id": "chapter", "index": 0, "title": "正文", "kind": "chapter",
                "audio_file": "chapters/chapter.m4a", "alignment_file": "alignments/chapter.json",
                "duration_ms": 0, "char_count": 4, "sentence_count": 1,
            }
            alignment_file = book / chapter["alignment_file"]
            manifest_file.write_text(json.dumps({"book_id": book.name, "chapters": [chapter]}))
            alignment_file.write_text(json.dumps({
                "audio_file": chapter["audio_file"], "reading_text_version": READING_TEXT_VERSION,
                "paragraphs": [{"display_text": "你好。", "sentences": [
                    {"id": "s1", "display_text": "你好。", "spoken_text": "你好。", "prosody": {}}
                ]}],
            }))

            class Provider:
                def __init__(self, speaker):
                    self.speaker = speaker

                def synthesize(self, text, **kwargs):
                    frames = 12000 if self.speaker == "serena" else 24000
                    return SynthesisResult(np.sin(np.arange(frames) * 0.11).astype(np.float32) * 0.1, 24000)

                def unload(self):
                    pass

            def run(speaker, *options):
                args = ["audiobook", "synthesize", "--book-dir", str(book), "--mode", "custom_voice",
                        "--speaker", speaker, *options]
                with patch("sys.argv", args), redirect_stdout(StringIO()):
                    self.assertEqual(main(), 0)

            with patch("audiobook.cli._provider_for_plan", side_effect=lambda plan, args: Provider(plan.speaker)) as provider:
                run("serena")
                original_audio = (book / chapter["audio_file"]).read_bytes()
                original_alignment = alignment_file.read_bytes()
                run("dylan", "--missing-only")
                run("dylan", "--missing-only")
                self.assertEqual(provider.call_count, 2)

            self.assertEqual((book / chapter["audio_file"]).read_bytes(), original_audio)
            self.assertEqual(alignment_file.read_bytes(), original_alignment)
            manifest = json.loads(manifest_file.read_text())
            self.assertEqual(manifest["voice_profile"]["speaker"], "serena")
            version, = manifest["voice_versions"]
            new_chapter, = version["chapters"]
            self.assertEqual(version["label"], "北京青年男声")
            self.assertGreater(new_chapter["duration_ms"], manifest["chapters"][0]["duration_ms"])
            self.assertTrue((book / new_chapter["audio_file"]).is_file())
            self.assertEqual(json.loads((book / new_chapter["alignment_file"]).read_text())["audio_file"],
                             new_chapter["audio_file"])
            remote, = scan_audiobooks(root)
            self.assertTrue(remote["chapters"][0]["ready"])
            self.assertTrue(remote["voice_versions"][0]["chapters"][0]["ready"])

    def test_author_voice_defaults_to_cosyvoice_and_can_switch_to_qwen(self):
        with tempfile.TemporaryDirectory() as folder:
            book = Path(folder)
            voice = book / "voice"
            voice.mkdir()
            (voice / "author_ref.wav").write_bytes(b"reference")
            (voice / "author_ref.txt").write_text("English reference.", encoding="utf-8")
            args = {"book_dir": book, "mode": "voice_clone", "ref_lang": "english"}

            cosyvoice = resolve_book_voice(**args)
            qwen = resolve_book_voice(**args, tts_engine="qwen")

            self.assertEqual(cosyvoice.voice_profile.model_id, COSYVOICE_MODEL_ID)
            self.assertEqual(cosyvoice.clone_strategy, "cross_lingual")
            self.assertIsNone(cosyvoice.ref_text)
            self.assertEqual(qwen.voice_profile.provider, "mlx-qwen3-tts")
            self.assertTrue(qwen.voice_key.startswith("clone_xvector:"))
            self.assertNotEqual(cosyvoice.voice_key, qwen.voice_key)
            (voice / "author_ref.wav").write_bytes(b"another recording with the same file name")
            changed_qwen = resolve_book_voice(**args, tts_engine="qwen")
            self.assertNotEqual(qwen.voice_key, changed_qwen.voice_key)

    def test_missing_author_voice_uses_selected_qwen_preset(self):
        with tempfile.TemporaryDirectory() as folder:
            plan = resolve_book_voice(Path(folder), speaker_override="serena")

            self.assertEqual(plan.voice_profile.provider, "mlx-qwen3-tts")
            self.assertEqual(plan.mode, "custom_voice")
            self.assertEqual(plan.speaker, "serena")

    def test_preset_skips_local_and_public_author_voice(self):
        with tempfile.TemporaryDirectory() as folder:
            book = Path(folder)
            reference = book / "author_ref.wav"
            reference.write_bytes(b"reference")
            with patch("audiobook.voice_resolver.find_public_author_voice") as find_public:
                plan = resolve_book_voice(
                    book, mode="custom_voice", ref_audio_override=reference,
                    speaker_override="serena", public_author="测试作者",
                )

            find_public.assert_not_called()
            self.assertEqual(plan.voice_profile.provider, "mlx-qwen3-tts")
            self.assertEqual(plan.speaker, "serena")
            self.assertIsNone(plan.ref_audio)

    def test_child_presets_use_distinct_references_with_the_qwen_base_model(self):
        with tempfile.TemporaryDirectory() as folder:
            book = Path(folder)
            keys = set()
            for speaker, reference in CHILD_VOICE_REFERENCES.items():
                with self.subTest(speaker=speaker):
                    plan = resolve_book_voice(book, mode="custom_voice", speaker_override=speaker)
                    self.assertEqual(plan.mode, "custom_voice")
                    self.assertEqual(plan.voice_profile.speaker, speaker)
                    self.assertEqual(plan.voice_profile.model_id, DEFAULT_VOICE_CLONE_MODEL)
                    self.assertEqual(plan.ref_audio, reference)
                    self.assertEqual(plan.clone_strategy, "xvector")
                    self.assertEqual(resolve_book_voice(book, speaker_override=speaker).voice_key, plan.voice_key)
                    keys.add(plan.voice_key)
            self.assertEqual(len(keys), len(CHILD_VOICE_REFERENCES))

    def test_author_preference_still_takes_priority_over_a_child_fallback(self):
        with tempfile.TemporaryDirectory() as folder:
            book = Path(folder)
            voice = book / "voice"
            voice.mkdir()
            reference = voice / "author_ref.wav"
            reference.write_bytes(b"reference")
            plan = resolve_book_voice(book, speaker_override="child_boy")

            self.assertEqual(plan.voice_profile.provider, "cosyvoice3-rl")
            self.assertEqual(plan.ref_audio, reference)

    def test_invalid_reference_reports_it_and_still_uses_cached_author_voice(self):
        with tempfile.TemporaryDirectory() as folder:
            book = Path(folder)
            saved_reference = book / "cached_author.wav"
            saved_reference.write_bytes(b"reference")
            output = StringIO()
            with redirect_stdout(output), patch(
                "audiobook.voice_resolver.find_public_author_voice", return_value=saved_reference
            ):
                plan = resolve_book_voice(
                    book, ref_audio_override=book / "uncle_fu",
                    speaker_override="uncle_fu", public_author="测试作者",
                )

            self.assertIn("参考音频「uncle_fu」无法读取", output.getvalue())
            self.assertEqual(plan.ref_audio, saved_reference)
            self.assertEqual(plan.voice_profile.model_id, COSYVOICE_MODEL_ID)
