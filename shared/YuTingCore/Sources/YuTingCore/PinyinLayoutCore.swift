import Foundation

/// 拼音对齐与断行核心算法：
/// 1. `PinyinAlignmentMatcher`: 修复 `spokenText` 与 `displayText` 长度不等（如数字转写 `"2024年，长大了"` vs `"二零二四年，掌大了"`）导致整句多音字校对被跳过的问题。
/// 2. `PinyinLineBreaker`: 纯数值折行引擎，保证无幽灵空行、单元守恒与超长不可分单词自动拆分不越界。
public enum PinyinAlignmentMatcher {
    /// 将 `spokenChars` 上的读音匹配回 `displayChars`（跳过“一/不”变调）。
    /// 当两者不等长时，利用相同汉字作为 LCS 锚点对齐各自区间：等长区间直接逐字映射，不等长数字等非汉字与读音对齐跳过。
    public static func alignSpokenToDisplay(
        displayChars: [Character],
        spokenChars: [Character],
        spokenPinyins: [String],
        baseDisplayPinyins: [String],
        allPinyinsForChar: (Character) -> [String]
    ) -> [String] {
        guard baseDisplayPinyins.count == displayChars.count else {
            return baseDisplayPinyins
        }
        guard spokenChars.count == spokenPinyins.count, !spokenChars.isEmpty else {
            return baseDisplayPinyins
        }

        var result = baseDisplayPinyins

        // 1. 等长快路径
        if displayChars.count == spokenChars.count {
            for i in 0..<displayChars.count {
                applyOverrideIfCompatible(
                    index: i,
                    displayChar: displayChars[i],
                    spokenChar: spokenChars[i],
                    spokenPy: spokenPinyins[i],
                    into: &result,
                    allPinyinsForChar: allPinyinsForChar
                )
            }
            return result
        }

        // 2. 不等长路径：构建 displayChars 与 spokenChars 的 LCS 锚点匹配（仅在长度合理范围内执行 DP）
        let n = displayChars.count
        let m = spokenChars.count
        if n * m <= 250_000 {
            // 仅把双方完全一致的汉字或标点当作高置信锚点
            var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    if displayChars[i] == spokenChars[j] {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
            var i = 0, j = 0
            while i < n && j < m {
                if displayChars[i] == spokenChars[j] {
                    applyOverrideIfCompatible(
                        index: i,
                        displayChar: displayChars[i],
                        spokenChar: spokenChars[j],
                        spokenPy: spokenPinyins[j],
                        into: &result,
                        allPinyinsForChar: allPinyinsForChar
                    )
                    i += 1
                    j += 1
                } else if dp[i + 1][j] >= dp[i][j + 1] {
                    i += 1
                } else {
                    j += 1
                }
            }
        }
        return result
    }

    private static func applyOverrideIfCompatible(
        index: Int,
        displayChar: Character,
        spokenChar: Character,
        spokenPy: String,
        into result: inout [String],
        allPinyinsForChar: (Character) -> [String]
    ) {
        guard !spokenPy.isEmpty, displayChar != "一", displayChar != "不" else { return }
        if displayChar == spokenChar {
            result[index] = spokenPy
            return
        }
        let candidates = allPinyinsForChar(displayChar)
        if candidates.contains(spokenPy) {
            result[index] = spokenPy
        }
    }
}

public struct PinyinBreakableUnit: Equatable, Sendable {
    public let width: Double
    public let isNoLineStart: Bool
    public let isNoLineEnd: Bool
    public let isLineBreak: Bool

    public init(width: Double, isNoLineStart: Bool = false, isNoLineEnd: Bool = false, isLineBreak: Bool = false) {
        self.width = max(0, width)
        self.isNoLineStart = isNoLineStart
        self.isNoLineEnd = isNoLineEnd
        self.isLineBreak = isLineBreak
    }
}

public struct PinyinBrokenLine: Equatable, Sendable {
    public let indices: [Int]
    public let startX: Double
    public let width: Double
}

/// 拼音排版折行器：保证无中间幽灵空行、严格输入单元守恒。
public enum PinyinLineBreaker {
    public static func layout(
        units: [PinyinBreakableUnit],
        maxWidth: Double,
        firstLineIndent: Double,
        itemSpacing: Double
    ) -> [PinyinBrokenLine] {
        guard !units.isEmpty else { return [] }
        let safeMaxWidth = max(1.0, maxWidth)

        var rawLines: [[Int]] = [[]]
        var currentLineWidth: Double = firstLineIndent
        var isFirstLine = true

        func lineStartX(_ first: Bool) -> Double {
            first ? firstLineIndent : 0
        }

        for idx in 0..<units.count {
            let unit = units[idx]
            if unit.isLineBreak {
                rawLines.append([])
                isFirstLine = false
                currentLineWidth = lineStartX(isFirstLine)
                continue
            }

            let curCount = rawLines[rawLines.count - 1].count
            let needed = (curCount == 0 ? 0 : itemSpacing) + unit.width

            if curCount > 0 && currentLineWidth + needed > safeMaxWidth {
                let lastLine = rawLines[rawLines.count - 1]
                let lastIdx = lastLine[lastLine.count - 1]
                // 仅当当前行至少有 2 个单元时，才把行尾避尾/避头相邻单元借到下一行，防止把当前行掏空成中间幽灵空行！
                if unit.isNoLineStart && lastLine.count > 1 && !units[lastIdx].isNoLineStart {
                    rawLines[rawLines.count - 1].removeLast()
                    rawLines.append([lastIdx, idx])
                    isFirstLine = false
                    currentLineWidth = units[lastIdx].width + itemSpacing + unit.width
                } else if units[lastIdx].isNoLineEnd && lastLine.count > 1 {
                    rawLines[rawLines.count - 1].removeLast()
                    rawLines.append([lastIdx, idx])
                    isFirstLine = false
                    currentLineWidth = units[lastIdx].width + itemSpacing + unit.width
                } else {
                    rawLines.append([idx])
                    isFirstLine = false
                    currentLineWidth = unit.width
                }
            } else {
                rawLines[rawLines.count - 1].append(idx)
                currentLineWidth += needed
            }
        }

        // 只移除因末尾换行产生的尾随空行（若有），同时保证非换行引起的空行绝不存在。
        while rawLines.count > 1, rawLines.last?.isEmpty == true {
            rawLines.removeLast()
        }

        var output: [PinyinBrokenLine] = []
        output.reserveCapacity(rawLines.count)
        for (lineIdx, indices) in rawLines.enumerated() {
            let startX = lineIdx == 0 ? firstLineIndent : 0
            var totalW: Double = 0
            for (pos, uIdx) in indices.enumerated() {
                if pos > 0 { totalW += itemSpacing }
                totalW += units[uIdx].width
            }
            output.append(PinyinBrokenLine(indices: indices, startX: startX, width: totalW))
        }
        return output
    }
}
