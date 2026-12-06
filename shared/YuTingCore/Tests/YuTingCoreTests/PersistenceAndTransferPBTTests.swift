import Foundation
import XCTest
@testable import YuTingCore

private struct TestStorePayload: Codable, Equatable, Sendable {
    var version: Int
    var items: [String]
}

private enum P2PTestEvent: Equatable {
    case file(String)
    case completed
}

final class PersistenceAndTransferPBTTests: XCTestCase {
    func testJSONFileStoreDebounceAndFlushConsistency() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("yuting-jsonstore-pbt-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        PBT.check(
            "JSONFileStoreLastWriteWinsOnFlush",
            iterations: 60,
            edgeCases: [[0], [1, 2, 3, 4, 5]],
            generator: { rng in
                let count = rng.nextInt(in: 1...20)
                return (0..<count).map { _ in rng.nextInt(in: 0...10_000) }
            }
        ) { versions in
            let caseDir = tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let store = JSONFileStore<TestStorePayload>(
                folderName: "data",
                fileName: "state.json",
                debounceSeconds: 0.05,
                baseDirectory: caseDir
            )
            defer { try? fm.removeItem(at: caseDir) }

            var lastPayload = TestStorePayload(version: 0, items: [])
            for v in versions {
                lastPayload = TestStorePayload(version: v, items: ["item-\(v)", "🐟"])
                store.scheduleSave(lastPayload)
            }
            store.flushSync()

            let reloaded = store.loadSync()
            return reloaded == lastPayload
        }
    }

    func testFormattersBoundsAndMonotonicity() {
        let edgeValues: [Int] = [0, -1, -999_999, Int.min / 2, 1, 59, 60, 3599, 3600, 3661, 86_400, 1_000_000_000]
        PBT.check(
            "FormattersNeverCrashOrEmitNegativeValues",
            iterations: 600,
            edgeCases: edgeValues,
            generator: { rng in
                switch rng.nextInt(in: 0...3) {
                case 0: return rng.nextInt(in: -500_000 ... -1)
                case 1: return rng.nextInt(in: 0...10_000)
                case 2: return rng.nextInt(in: 10_000...50_000_000)
                default: return rng.nextInt(in: 1_000_000_000...Int.max / 4)
                }
            },
            shrink: Shrink.int
        ) { value in
            let secStr = YuTingFormatters.timeString(fromSeconds: value)
            let msStr = YuTingFormatters.timeString(fromMs: value)
            let sizeStr = YuTingFormatters.fileSizeSummary(bytes: value)
            let durStr = YuTingFormatters.durationSummary(ms: value)
            let statsStr = YuTingFormatters.statsDurationSummary(seconds: value)

            guard !secStr.contains("-"), !msStr.contains("-"), !sizeStr.contains("-"),
                  !durStr.isEmpty, !statsStr.isEmpty else {
                return false
            }

            if value <= 0 {
                if sizeStr != "0 MB" { return false }
                if secStr != "00:00" { return false }
            } else {
                // 正体积绝不四舍五入显示为 0.0 MB
                if sizeStr == "0.0 MB" || sizeStr == "0 MB" { return false }
            }

            // 校验时钟格式 HH:MM:SS 且小时在 0...23 范围内
            let date = Date(timeIntervalSince1970: TimeInterval(value % 2_000_000_000))
            let clock = YuTingFormatters.clockTimeString(from: date, timeZone: TimeZone(secondsFromGMT: (value % 24) * 1800) ?? .current)
            let parts = clock.split(separator: ":")
            guard parts.count == 3,
                  let hh = Int(parts[0]), (0...23).contains(hh),
                  let mm = Int(parts[1]), (0...59).contains(mm),
                  let ss = Int(parts[2]), (0...59).contains(ss) else {
                return false
            }

            return true
        }
    }

    func testP2PReceiveCompletionGateInterleavingInvariant() {
        PBT.check(
            "P2PCompletionGateTriggersExactlyOnceOnlyWhenBothReady",
            iterations: 500,
            generator: { rng -> (expected: Int, events: [P2PTestEvent]) in
                let expected = rng.nextInt(in: 1...8)
                let filenames = (0..<expected).map { "ch_\($0).m4a" }
                var events: [P2PTestEvent] = []

                let omitOne = rng.nextBool(probabilityTrue: 0.2)
                let activeFiles = omitOne ? Array(filenames.dropLast()) : filenames
                for f in activeFiles {
                    events.append(.file(f))
                    // 故意掺杂重复到达或空白干扰
                    if rng.nextBool(probabilityTrue: 0.35) {
                        events.append(.file(f))
                    }
                    if rng.nextBool(probabilityTrue: 0.15) {
                        events.append(.file("  "))
                    }
                }
                if rng.nextBool(probabilityTrue: 0.85) {
                    events.append(.completed)
                }
                // 洗牌制造任意交错序列（控制信令先于/夹杂于/晚于最后资源文件）
                for i in stride(from: events.count - 1, through: 1, by: -1) {
                    let j = rng.nextInt(in: 0...i)
                    events.swapAt(i, j)
                }
                return (expected, events)
            }
        ) { sample in
            let (expected, events) = sample
            var gate = P2PReceiveCompletionGate(expectedFiles: expected)
            var uniqueFiles = Set<String>()
            var completedSeen = false
            var triggerCount = 0

            for event in events {
                switch event {
                case .file(let path):
                    gate.markFileFinished(relativePath: path)
                    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        uniqueFiles.insert(trimmed)
                    }
                case .completed:
                    gate.markCompletedSignal()
                    completedSeen = true
                }

                let didTrigger = gate.consumeFinalizeTriggerIfReady()
                if didTrigger {
                    triggerCount += 1
                    // 触发条件充要性检查
                    if !(completedSeen && uniqueFiles.count >= expected && triggerCount == 1) {
                        return false
                    }
                    // 重入幂等检查
                    if gate.consumeFinalizeTriggerIfReady() {
                        return false
                    }
                } else {
                    // 未触发前：若未完成或已消费完触发器均合法；若两者均刚满足却未消费则是 bug
                    if completedSeen && uniqueFiles.count >= expected && triggerCount == 0 {
                        return false
                    }
                }
            }

            let shouldHaveTriggered = completedSeen && uniqueFiles.count >= expected
            return triggerCount == (shouldHaveTriggered ? 1 : 0)
        }
    }
}
