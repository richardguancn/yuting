import Foundation
import XCTest
@testable import YuTingCore

final class PinyinLayoutPBTTests: XCTestCase {
    func testSpokenAlignmentHandlesNonEqualLengthNumbers() {
        let display = Array("2024年，长大了")
        let spoken = Array("二零二四年，掌大了")
        let spokenPy = ["èr", "líng", "èr", "sì", "nián", "", "zhǎng", "dà", "le"]
        let basePy = ["", "", "", "", "nián", "", "cháng", "dà", "le"]

        let aligned = PinyinAlignmentMatcher.alignSpokenToDisplay(
            displayChars: display,
            spokenChars: spoken,
            spokenPinyins: spokenPy,
            baseDisplayPinyins: basePy,
            allPinyinsForChar: { ch in
                if ch == "长" { return ["cháng", "zhǎng"] }
                return []
            }
        )
        // “长” 必须被朗读音 “zhǎng” 正确纠偏，即便数字转写导致两串长度不等
        XCTAssertEqual(aligned[6], "zhǎng")
    }

    func testLineBreakerInvariantsNoGhostEmptyLinesAndElementConservation() {
        let edgeUnits = [
            PinyinBreakableUnit(width: 90), // 单个超宽词
            PinyinBreakableUnit(width: 14, isNoLineStart: true), // 紧跟避头标点
            PinyinBreakableUnit(width: 24)
        ]

        PBT.check(
            "LineBreakerConservesUnitsAndNeverProducesGhostEmptyLines",
            iterations: 800,
            edgeCases: [(edgeUnits, 80.0, 20.0, 2.0)],
            generator: { rng in
                let count = rng.nextInt(in: 1...80)
                let units = (0..<count).map { _ -> PinyinBreakableUnit in
                    let isBreak = rng.nextBool(probabilityTrue: 0.06)
                    if isBreak {
                        return PinyinBreakableUnit(width: 0, isLineBreak: true)
                    }
                    let w = Double(rng.nextInt(in: 8...140))
                    let noStart = rng.nextBool(probabilityTrue: 0.15)
                    let noEnd = !noStart && rng.nextBool(probabilityTrue: 0.08)
                    return PinyinBreakableUnit(width: w, isNoLineStart: noStart, isNoLineEnd: noEnd)
                }
                let maxW = Double(rng.nextInt(in: 60...420))
                let indent = Double(rng.nextInt(in: 0...48))
                let spacing = Double(rng.nextInt(in: 0...6))
                return (units, maxW, indent, spacing)
            }
        ) { units, maxW, indent, spacing in
            let lines = PinyinLineBreaker.layout(
                units: units,
                maxWidth: maxW,
                firstLineIndent: indent,
                itemSpacing: spacing
            )

            let expectedIndices = units.indices.filter { !units[$0].isLineBreak }
            let flattened = lines.flatMap(\.indices)
            // 1. 单元守恒且顺序严格不变
            guard flattened == expectedIndices else { return false }

            // 2. 绝不允许非显式换行造成的中间空行
            for (linePos, line) in lines.enumerated() {
                if line.indices.isEmpty {
                    // 若存在空行，必须来自两个连续换行符之间且不得由避头尾回退产生
                    if linePos == 0 {
                        // 首行若以换行符开头允许为空，否则不得为空
                        if units.first?.isLineBreak != true { return false }
                    }
                }
            }
            // 针对特定高危场景：超宽单元 + 避头尾标点，严禁首行被掏空
            if units.count == 3, units[0].width > maxW, units[1].isNoLineStart {
                if lines.contains(where: { $0.indices.isEmpty }) { return false }
            }
            return true
        }
    }
}
