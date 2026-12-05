import unittest

from audiobook.models import ParsedParagraph
from audiobook.reading_text import prepare_reading_paragraphs
from audiobook.text_normalizer import normalize_for_tts, split_sentences_with_offsets


class ReadingTextTests(unittest.TestCase):
    def test_name_separator_and_hyphenated_name(self):
        paragraphs = prepare_reading_paragraphs([
            ParsedParagraph("body", "凯西?亚当姆斯基（Kathy Adams-", "p0001"),
            ParsedParagraph("body", "ki)做了秘书工作。事情如何?刘明（Liu Ming）会回答。", "p0002"),
        ])
        self.assertEqual([p.source_id for p in paragraphs], ["p0001"])
        self.assertEqual(
            [sentence for sentence, _, _ in split_sentences_with_offsets(paragraphs[0].text)],
            ["凯西·亚当姆斯基（Kathy Adamski)做了秘书工作。", "事情如何?", "刘明（Liu Ming）会回答。"],
        )

    def test_scan_lines_are_joined_at_broken_words(self):
        paragraphs = prepare_reading_paragraphs([
            ParsedParagraph("body", "这名学生为什么在课堂上睡"),
            ParsedParagraph("body", "觉?是睡眠不足(内因)?还"),
            ParsedParagraph("body", "是厌倦了讲课内容(外因】?"),
        ])
        self.assertEqual(
            [sentence for sentence, _, _ in split_sentences_with_offsets(paragraphs[0].text)],
            ["这名学生为什么在课堂上睡觉?", "是睡眠不足(内因)?", "还是厌倦了讲课内容(外因】?"],
        )

    def test_chart_labels_are_retained_for_display(self):
        paragraphs = prepare_reading_paragraphs([
            ParsedParagraph("heading", "小结"),
            ParsedParagraph("body", "低"),
            ParsedParagraph("body", "中 高"),
            ParsedParagraph("body", "墓碑高度"),
            ParsedParagraph("body", "图1—5墓碑高度与长寿间的关系"),
            ParsedParagraph("body", "为什么？"),
        ])
        self.assertEqual([p.read_aloud for p in paragraphs], [True, False, False, False, True, True])
        self.assertEqual(paragraphs[1].text, "低")
        self.assertEqual(split_sentences_with_offsets(paragraphs[-1].text)[0][0], "为什么？")

    def test_table_artifacts_do_not_generate_short_readings(self):
        original = "所以┏━━━┓┃X┃Y┃这是一句仍可完整阅读的正文。┃旧"
        spans = split_sentences_with_offsets(original)
        self.assertEqual([text for text, _, _ in spans], ["这是一句仍可完整阅读的正文。"])
        self.assertTrue(all(text == original[start:end] for text, start, end in spans))

    def test_long_segment_keeps_intact_parenthetical_and_decimal(self):
        name = "南康涅狄格州立大学（Southern Connecticut State University）"
        original = "为了核对本研究所用的样本数据并补充必要的教材说明，" * 2 + name + "的数据共有3,500条。"
        spans = split_sentences_with_offsets(original, max_chars=42)
        self.assertTrue(any(name in text and "3,500" in text for text, _, _ in spans))
        self.assertEqual("".join(text for text, _, _ in spans), original)

    def test_bracketed_notes_split_naturally_and_keep_their_text(self):
        original = "[有人问，能在抽烟时祈祷吗？另一个人给出了回答。]后面是正文。"
        spans = split_sentences_with_offsets(original)
        self.assertEqual(
            [normalize_for_tts(text) for text, _, _ in spans],
            ["有人问，能在抽烟时祈祷吗？", "另一个人给出了回答。", "后面是正文。"],
        )


if __name__ == "__main__":
    unittest.main()
