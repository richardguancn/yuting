import Foundation

/// 跨 Mac/iOS 共享的无锁线程安全格式化工具。
public enum YuTingFormatters {
    /// 格式化秒数为 `HH:MM:SS` 或 `MM:SS`（全程使用 64 位整数排版，防止极大秒数下 C `%d` 32 位截断溢出为负数）。
    public static func timeString(fromSeconds totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let seconds = clamped % 60
        let mm = minutes < 10 ? "0\(minutes)" : "\(minutes)"
        let ss = seconds < 10 ? "0\(seconds)" : "\(seconds)"
        if hours > 0 {
            return "\(hours):\(mm):\(ss)"
        }
        return "\(mm):\(ss)"
    }

    /// 格式化毫秒数为 `HH:MM:SS` 或 `MM:SS`。
    public static func timeString(fromMs ms: Int) -> String {
        timeString(fromSeconds: max(0, ms) / 1000)
    }

    /// 格式化时间戳为 `HH:MM:SS`（纯整数历法运算，线程安全且无锁）。
    public static func clockTimeString(from date: Date, timeZone: TimeZone = .current) -> String {
        let secondsSinceEpoch = Int(date.timeIntervalSince1970) + timeZone.secondsFromGMT(for: date)
        let mod = ((secondsSinceEpoch % 86400) + 86400) % 86400
        let hour = mod / 3600
        let minute = (mod % 3600) / 60
        let second = mod % 60
        return String(format: "%02d:%02d:%02d", hour, minute, second)
    }

    /// 格式化阅读/音频时长摘要（例：`1小时15分`、`12分钟`、`<1分钟`）。
    public static func durationSummary(ms: Int) -> String {
        let clamped = max(0, ms)
        if clamped == 0 {
            return String(localized: "0分钟")
        }
        let mins = clamped / 60000
        if mins == 0 {
            return String(localized: "1分钟")
        }
        if mins >= 60 {
            return String(localized: "\(mins / 60)小时\(mins % 60)分")
        }
        return String(localized: "\(mins)分钟")
    }

    /// 格式化累计听书秒数（用于统计卡片）。
    public static func statsDurationSummary(seconds: Int) -> String {
        let total = max(0, seconds)
        if total < 60 {
            return String(localized: "\(total)秒")
        }
        let mins = total / 60
        if mins < 60 {
            return String(localized: "\(mins)分钟")
        }
        let hours = mins / 60
        let remain = mins % 60
        if remain == 0 {
            return String(localized: "\(hours)小时")
        }
        return String(localized: "\(hours)小时\(remain)分")
    }

    /// 统一字节体积摘要：0 字节返回 `0 MB`，大于 0 不足 0.1 MB 展示 `0.1 MB`。
    public static func fileSizeSummary(bytes: Int) -> String {
        guard bytes > 0 else { return "0 MB" }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1024 {
            return String(format: "%.1f GB", mb / 1024.0)
        }
        return String(format: "%.1f MB", max(0.1, mb))
    }
}
