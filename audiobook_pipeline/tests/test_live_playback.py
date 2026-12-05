import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import numpy as np
import soundfile as sf

from audiobook.audio_packager import synthesize_alignment_chapter
from audiobook.reading_text import READING_TEXT_VERSION
from audiobook.tts.base import SynthesisResult


class LivePlaybackTests(unittest.TestCase):
    def test_first_sentence_is_playable_before_batch_and_resume_reuses_it(self):
        with tempfile.TemporaryDirectory() as folder:
            book = Path(folder)
            (book / "alignments").mkdir()
            live = book / "live"
            chapter = book / "chapters" / "chapter.m4a"
            (book / "alignments" / "chapter.json").write_text(json.dumps({
                "audio_file": "chapters/chapter.m4a",
                "reading_text_version": READING_TEXT_VERSION,
                "paragraphs": [{
                    "display_text": "第一句。第二句。第三句。",
                    "sentences": [
                        {"id": f"s{i}", "spoken_text": text, "display_text": text, "prosody": {}}
                        for i, text in enumerate(("第一句。", "第二句。", "第三句。"), start=1)
                    ],
                }],
            }), encoding="utf-8")

            def clips():
                return json.loads((live / "chapter.json").read_text(encoding="utf-8"))

            def audio_file(index):
                return book / ".cache_wav" / "chapter" / clips()[index]["file"]

            test = self
            calls = []
            result = SynthesisResult(np.full(2400, 0.05, dtype=np.float32), 24000)

            class Provider:
                def synthesize(self, text, **kwargs):
                    calls.append(text)
                    test.assertFalse(audio_file(0).exists())
                    test.assertFalse(chapter.exists())
                    return result

                def synthesize_batch(self, items, *, language, batch_size, on_item_done):
                    test.assertEqual([item[0] for item in items], [1, 2])
                    test.assertEqual(sf.info(audio_file(0)).frames, 2400)
                    test.assertFalse(chapter.exists())
                    for index, text, _ in reversed(items):
                        calls.append(text)
                        on_item_done(index, result)
                    test.assertEqual([clip["file"].split("_")[0] for clip in clips()], ["s1", "s2", "s3"])

            def placeholder_encode(raw, destination):
                self.assertEqual(sf.info(raw).frames, 30240)
                destination.parent.mkdir(exist_ok=True)
                destination.touch()

            with patch("audiobook.audio_packager.encode_m4a_loudnorm", placeholder_encode), \
                 patch("audiobook.pipeline.probe_audio_duration_ms", return_value=1260):
                synthesize_alignment_chapter(book, "chapter", Provider, "test", live_playback_dir=live)
                self.assertEqual(calls, ["第一句。", "第三句。", "第二句。"])
                self.assertTrue(chapter.exists())

                def unexpected_load():
                    self.fail("已生成的音频应直接复用")

                synthesize_alignment_chapter(book, "chapter", unexpected_load, "test", live_playback_dir=live)
