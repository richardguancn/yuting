import Foundation
import XCTest

/// 轻量级可复现随机 + 自动最小反例收缩（Shrinking）的基于属性测试（PBT）引擎。
public struct SplitMix64: Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }

    public mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    public mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(bitPattern: Int64(range.upperBound) &- Int64(range.lowerBound))
        if span == UInt64.max {
            return Int(truncatingIfNeeded: nextUInt64())
        }
        let val = nextUInt64() % (span + 1)
        return Int(Int64(range.lowerBound) &+ Int64(bitPattern: val))
    }

    public mutating func nextBool(probabilityTrue: Double = 0.5) -> Bool {
        let scaled = Double(nextUInt64() >> 11) / Double(1 << 53)
        return scaled < probabilityTrue
    }

    public mutating func pick<T>(_ array: [T]) -> T {
        precondition(!array.isEmpty)
        let idx = Int(nextUInt64() % UInt64(array.count))
        return array[idx]
    }
}

public enum Shrink {
    public static func int(_ value: Int) -> [Int] {
        guard value != 0 else { return [] }
        var out = [0]
        if value < 0 { out.append(-value) }
        var cur = value / 2
        while cur != 0 {
            out.append(value - cur)
            cur /= 2
        }
        return Array(Set(out)).filter { abs($0) < abs(value) }.sorted { abs($0) < abs($1) }
    }

    public static func string(_ s: String) -> [String] {
        guard !s.isEmpty else { return [] }
        var out: [String] = [""]
        let chars = Array(s)
        if chars.count > 1 {
            out.append(String(chars.prefix(chars.count / 2)))
            out.append(String(chars.suffix(chars.count / 2)))
            for i in 0..<min(chars.count, 8) {
                var copy = chars
                copy.remove(at: i)
                out.append(String(copy))
            }
        }
        return out
    }

    public static func array<T>(_ arr: [T]) -> [[T]] {
        guard !arr.isEmpty else { return [] }
        var out: [[T]] = [[]]
        if arr.count > 1 {
            out.append(Array(arr.prefix(arr.count / 2)))
            out.append(Array(arr.suffix(arr.count / 2)))
            for i in 0..<min(arr.count, 8) {
                var copy = arr
                copy.remove(at: i)
                out.append(copy)
            }
        }
        return out
    }
}

public final class PBTMetrics {
    public static let shared = PBTMetrics()
    private var totalCasesExecuted = 0
    private let lock = NSLock()

    public func record(cases: Int) {
        lock.lock()
        totalCasesExecuted += cases
        lock.unlock()
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalCasesExecuted
    }
}

public enum PBT {
    /// 执行属性检查；若失败则自动对反例执行最多 64 轮收缩以定位最小反例。
    public static func check<T>(
        _ name: String,
        iterations: Int = 400,
        seed: UInt64 = 0x5954_5554_494E_4701,
        edgeCases: [T] = [],
        generator: (inout SplitMix64) -> T,
        shrink: (T) -> [T] = { _ in [] },
        file: StaticString = #filePath,
        line: UInt = #line,
        property: (T) throws -> Bool
    ) {
        var rng = SplitMix64(seed: seed ^ UInt64(truncatingIfNeeded: name.hashValue))
        var totalExecuted = 0

        func runAndShrink(_ failingInput: T, iterationLabel: String, failureMessage: String?) {
            var minimal = failingInput
            var steps = 0
            outer: while steps < 64 {
                for candidate in shrink(minimal) {
                    steps += 1
                    let stillFails: Bool
                    do {
                        stillFails = try !property(candidate)
                    } catch {
                        stillFails = true
                    }
                    if stillFails {
                        minimal = candidate
                        continue outer
                    }
                }
                break
            }
            let extra = failureMessage.map { " (\($0))" } ?? ""
            XCTFail(
                "PBT 属性违反 [\(name)] at \(iterationLabel), seed=\(seed)\(extra)\n原始反例: \(failingInput)\n最小收缩反例: \(minimal)",
                file: file,
                line: line
            )
        }

        for (idx, edge) in edgeCases.enumerated() {
            totalExecuted += 1
            do {
                if try !property(edge) {
                    PBTMetrics.shared.record(cases: totalExecuted)
                    runAndShrink(edge, iterationLabel: "edge[\(idx)]", failureMessage: nil)
                    return
                }
            } catch {
                PBTMetrics.shared.record(cases: totalExecuted)
                runAndShrink(edge, iterationLabel: "edge[\(idx)]", failureMessage: "threw \(error)")
                return
            }
        }

        for i in 0..<iterations {
            totalExecuted += 1
            let value = generator(&rng)
            do {
                if try !property(value) {
                    PBTMetrics.shared.record(cases: totalExecuted)
                    runAndShrink(value, iterationLabel: "iter[\(i)]", failureMessage: nil)
                    return
                }
            } catch {
                PBTMetrics.shared.record(cases: totalExecuted)
                runAndShrink(value, iterationLabel: "iter[\(i)]", failureMessage: "threw \(error)")
                return
            }
        }

        PBTMetrics.shared.record(cases: totalExecuted)
    }

    public static func randomString(_ rng: inout SplitMix64, maxLen: Int = 24, alphabet: [Character]? = nil) -> String {
        let defaultChars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-/\\%?# 鱼听汉字一不𠀀😀")
        let pool = alphabet ?? defaultChars
        let len = rng.nextInt(in: 0...maxLen)
        var s = String()
        s.reserveCapacity(len)
        for _ in 0..<len {
            s.append(rng.pick(pool))
        }
        return s
    }
}
