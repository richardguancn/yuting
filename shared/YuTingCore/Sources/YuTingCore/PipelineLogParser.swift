import Foundation

/// 线性 O(N) 日志块切行器 + 结构化事件/文本正则路由器。
/// 修复 `removeSubrange(0...idx)` O(M^2) 搬移、跨 chunk UTF-8 撕裂、双重全盘扫描以及非行首 `[INFO] 1/2` 进度劫持。
public struct LineChunkSplitter: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ chunk: Data) -> [String] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        return drainCompleteLines()
    }

    public mutating func finishRemaining() -> [String] {
        guard !buffer.isEmpty else { return [] }
        defer { buffer.removeAll(keepingCapacity: false) }
        if let text = String(data: buffer, encoding: .utf8) {
            return text.isEmpty ? [] : [text]
        }
        // 用损失容错解码尾端残缺字节，绝不静默丢弃整行有效内容
        let fallback = String(decoding: buffer, as: UTF8.self)
        return fallback.isEmpty ? [] : [fallback]
    }

    private mutating func drainCompleteLines() -> [String] {
        var lines: [String] = []
        var lineStart = buffer.startIndex
        var consumedEnd = buffer.startIndex

        var i = buffer.startIndex
        while i < buffer.endIndex {
            let b = buffer[i]
            if b == 0x0A || b == 0x0D { // \n or \r
                let slice = buffer[lineStart..<i]
                if !slice.isEmpty {
                    let line = String(data: slice, encoding: .utf8) ?? String(decoding: slice, as: UTF8.self)
                    lines.append(line)
                }
                // 吞掉配对的 \r\n
                var next = buffer.index(after: i)
                if b == 0x0D, next < buffer.endIndex, buffer[next] == 0x0A {
                    next = buffer.index(after: next)
                }
                lineStart = next
                consumedEnd = next
                i = next
            } else {
                i = buffer.index(after: i)
            }
        }

        if consumedEnd > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<consumedEnd)
        }
        return lines
    }
}

public enum ParsedPipelineAction: Equatable, Sendable {
    case ignoreNoise
    case logOnly(String)
    case chapterStart(chapterId: String)
    case sentenceProgress(chapterId: String, current: Int, total: Int, preview: String)
    case libraryChanged
}

public struct PipelineEventRouter: Sendable {
    public static let eventLinePrefix = "@@YUTING_EVENT:"
    private(set) var structuredEventsObserved = false

    public init() {}

    public mutating func reset() {
        structuredEventsObserved = false
    }

    public static func shouldSuppressNoiseLine(_ line: String) -> Bool {
        if line.contains("multiprocessing/resource_tracker.py") { return true }
        if line.contains("UserWarning: resource_tracker") { return true }
        if line.trimmingCharacters(in: .whitespaces) == "warnings.warn(" { return true }
        return false
    }

    public mutating func process(line: String, hasActiveTask: Bool) -> [ParsedPipelineAction] {
        if Self.shouldSuppressNoiseLine(line) {
            return [.ignoreNoise]
        }
        guard hasActiveTask else {
            if line.hasPrefix(Self.eventLinePrefix) { return [.ignoreNoise] }
            return [.logOnly(line)]
        }

        if line.hasPrefix(Self.eventLinePrefix) {
            let jsonText = String(line.dropFirst(Self.eventLinePrefix.count))
            if let data = jsonText.data(using: .utf8),
               let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let event = payload["event"] as? String {
                structuredEventsObserved = true
                switch event {
                case "chapter_start":
                    let cid = (payload["chapter_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cid.isEmpty {
                        return [.chapterStart(chapterId: cid)]
                    }
                    return []
                case "chapter_complete", "library_changed":
                    return [.libraryChanged]
                default:
                    return []
                }
            }
        }

        var actions: [ParsedPipelineAction] = [.logOnly(line)]
        if !structuredEventsObserved, let cid = Self.matchChapterStart(line) {
            actions.append(.chapterStart(chapterId: cid))
            return actions
        }
        if let (cid, cur, tot, preview) = Self.matchSentenceProgress(line) {
            actions.append(.sentenceProgress(chapterId: cid, current: cur, total: tot, preview: preview))
            return actions
        }
        if !structuredEventsObserved && (Self.matchChapterComplete(line) != nil || line.hasPrefix("使用作者公开原声：")) {
            actions.append(.libraryChanged)
        }
        return actions
    }

    public static func matchChapterStart(_ line: String) -> String? {
        let prefix = "=== 开始合成章节："
        let suffix = " ==="
        guard line.hasPrefix(prefix), line.hasSuffix(suffix) else { return nil }
        return String(line.dropFirst(prefix.count).dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
    }

    public static func matchChapterComplete(_ line: String) -> String? {
        let prefix = "=== 完成 "
        guard line.hasPrefix(prefix), let colon = line.firstIndex(of: ":") else { return nil }
        let start = line.index(line.startIndex, offsetBy: prefix.count)
        guard start < colon else { return nil }
        return String(line[start..<colon]).trimmingCharacters(in: .whitespaces)
    }

    /// 严格行首锚定 `[chapterId] current/total (...) - preview`，拒绝匹配中间含 `[INFO] 1/2` 的噪音日志。
    public static func matchSentenceProgress(_ line: String) -> (String, Int, Int, String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["),
              let closeBracket = trimmed.firstIndex(of: "]") else {
            return nil
        }
        let cidStart = trimmed.index(after: trimmed.startIndex)
        guard cidStart < closeBracket else { return nil }
        let cid = String(trimmed[cidStart..<closeBracket]).trimmingCharacters(in: .whitespaces)
        guard !cid.isEmpty, !cid.contains(" ") else { return nil }

        let rest = trimmed[trimmed.index(after: closeBracket)...].trimmingCharacters(in: .whitespaces)
        guard let slash = rest.firstIndex(of: "/"),
              let spaceAfterTotal = rest[slash...].firstIndex(of: " "),
              let current = Int(rest[..<slash]),
              let total = Int(rest[rest.index(after: slash)..<spaceAfterTotal]),
              current >= 0, total > 0, current <= total else {
            return nil
        }
        let preview: String
        if let dashRange = rest.range(of: " - ") {
            preview = String(rest[dashRange.upperBound...])
        } else {
            preview = ""
        }
        return (cid, current, total, preview)
    }
}
