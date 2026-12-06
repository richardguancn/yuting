import Foundation

public enum BookArchiveCodecError: Error, Equatable, Sendable {
    case invalidMagicHeader
    case unsupportedVersion(UInt8)
    case unsafeRelativePath(String)
    case invalidBookId(String)
    case fileCountExceeded(UInt32)
    case fileSizeExceeded(UInt64)
    case pathTooLong(Int)
    case duplicateRelativePath(String)
    case fileSizeChangedDuringArchive(String, expected: UInt64, actual: UInt64)
    case truncatedArchive
}

public struct ArchiveEntryDescriptor: Equatable, Sendable {
    public let relativePath: String
    public let url: URL
    public let size: UInt64

    public init(relativePath: String, url: URL, size: UInt64) {
        self.relativePath = relativePath
        self.url = url
        self.size = size
    }
}

/// 统一 `.yutingbook` 流式归档编解码器与安全校验。
/// 格式：Magic("YTBK", 4B) + Version(1B) + FileCount(UInt32 LE) + [PathLen(UInt16 LE) + UTF8Path + FileSize(UInt64 LE) + RawBytes]...
public enum BookArchiveCodec {
    public static let magicBytes: [UInt8] = [0x59, 0x54, 0x42, 0x4B] // "YTBK"
    public static let formatVersion: UInt8 = 1
    public static let maxArchiveFiles: UInt32 = 50_000
    public static let maxSingleFileBytes: UInt64 = 4 * 1024 * 1024 * 1024
    public static let maxPathUTF8Bytes: Int = 4096
    public static let chunkSize: Int = 1024 * 1024

    public static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public static func readLittleEndian<T: FixedWidthInteger>(_ type: T.Type, from data: Data, at offset: Int) throws -> T {
        let width = MemoryLayout<T>.size
        guard offset >= 0, offset + width <= data.count else {
            throw BookArchiveCodecError.truncatedArchive
        }
        var value: T = 0
        _ = withUnsafeMutableBytes(of: &value) { dest in
            data.copyBytes(to: dest, from: offset..<(offset + width))
        }
        return T(littleEndian: value)
    }

    public static func readExact(from handle: FileHandle, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var collected = Data()
        collected.reserveCapacity(min(count, chunkSize))
        while collected.count < count {
            let chunk = try handle.read(upToCount: count - collected.count) ?? Data()
            if chunk.isEmpty {
                throw BookArchiveCodecError.truncatedArchive
            }
            collected.append(chunk)
        }
        return collected
    }

    /// 校验并按相对路径去重（保留先出现的条目），避免多音色同对齐文件重复打包及运行时整数溢出 trap。
    public static func deduplicateAndValidateEntries(_ entries: [ArchiveEntryDescriptor]) throws -> [ArchiveEntryDescriptor] {
        guard UInt64(entries.count) <= UInt64(maxArchiveFiles) else {
            throw BookArchiveCodecError.fileCountExceeded(UInt32(clamping: entries.count))
        }
        var seen = Set<String>()
        var result: [ArchiveEntryDescriptor] = []
        result.reserveCapacity(entries.count)
        for entry in entries {
            guard YuTingPathSafety.isSafeRelativePath(entry.relativePath) else {
                throw BookArchiveCodecError.unsafeRelativePath(entry.relativePath)
            }
            let pathBytes = entry.relativePath.utf8.count
            guard pathBytes <= maxPathUTF8Bytes, pathBytes <= Int(UInt16.max) else {
                throw BookArchiveCodecError.pathTooLong(pathBytes)
            }
            guard entry.size <= maxSingleFileBytes else {
                throw BookArchiveCodecError.fileSizeExceeded(entry.size)
            }
            if seen.insert(entry.relativePath).inserted {
                result.append(entry)
            }
        }
        return result
    }

    /// 严格按 `entry.size` 写入流式归档，验证写入过程文件大小未发生截断或扩张（保证头部 `FileSize == RawBytes` 守恒）。
    public static func writeArchive(
        entries rawEntries: [ArchiveEntryDescriptor],
        to outURL: URL,
        progress: ((Double) -> Void)? = nil
    ) throws {
        let entries = try deduplicateAndValidateEntries(rawEntries)
        let totalBytes = max(UInt64(1), entries.reduce(UInt64(0)) { $0 + $1.size })

        let fm = FileManager.default
        if fm.fileExists(atPath: outURL.path) {
            try fm.removeItem(at: outURL)
        }
        fm.createFile(atPath: outURL.path, contents: nil)
        do {
            let writer = try FileHandle(forWritingTo: outURL)
            defer { try? writer.close() }

            var header = Data(magicBytes)
            header.append(formatVersion)
            appendLittleEndian(UInt32(entries.count), to: &header)
            try writer.write(contentsOf: header)

            var writtenTotal: UInt64 = 0
            for entry in entries {
                let pathData = Data(entry.relativePath.utf8)
                var meta = Data()
                appendLittleEndian(UInt16(pathData.count), to: &meta)
                meta.append(pathData)
                appendLittleEndian(entry.size, to: &meta)
                try writer.write(contentsOf: meta)

                let reader = try FileHandle(forReadingFrom: entry.url)
                defer { try? reader.close() }

                var writtenEntryBytes: UInt64 = 0
                while writtenEntryBytes < entry.size {
                    let remain = Int(min(UInt64(chunkSize), entry.size - writtenEntryBytes))
                    let chunk = try reader.read(upToCount: remain) ?? Data()
                    if chunk.isEmpty {
                        throw BookArchiveCodecError.fileSizeChangedDuringArchive(
                            entry.relativePath,
                            expected: entry.size,
                            actual: writtenEntryBytes
                        )
                    }
                    try writer.write(contentsOf: chunk)
                    writtenEntryBytes += UInt64(chunk.count)
                    writtenTotal += UInt64(chunk.count)
                    progress?(min(1.0, Double(writtenTotal) / Double(totalBytes)))
                }
                // 探测文件是否在打包过程中被追加扩大
                let extra = try reader.read(upToCount: 1) ?? Data()
                if !extra.isEmpty {
                    throw BookArchiveCodecError.fileSizeChangedDuringArchive(
                        entry.relativePath,
                        expected: entry.size,
                        actual: writtenEntryBytes + UInt64(extra.count)
                    )
                }
            }
            progress?(1.0)
        } catch {
            try? fm.removeItem(at: outURL)
            throw error
        }
    }

    /// 流式解包至 `stagingDir`，校验 magic、版本、文件数上限、路径安全性与单文件大小上限。
    public static func extractArchive(
        from sourceURL: URL,
        to stagingDir: URL,
        totalArchiveBytes: UInt64,
        progress: ((Double) -> Void)? = nil
    ) throws {
        let fm = FileManager.default
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }

        let header = try readExact(from: reader, count: 9)
        guard Array(header.prefix(4)) == magicBytes else {
            throw BookArchiveCodecError.invalidMagicHeader
        }
        let version = header[4]
        guard version == formatVersion else {
            throw BookArchiveCodecError.unsupportedVersion(version)
        }
        let fileCount = try readLittleEndian(UInt32.self, from: header, at: 5)
        guard fileCount <= maxArchiveFiles else {
            throw BookArchiveCodecError.fileCountExceeded(fileCount)
        }

        let safeTotal = max(UInt64(1), totalArchiveBytes)
        var readBytes: UInt64 = 9
        var seenPaths = Set<String>()

        for _ in 0..<fileCount {
            let pathLenData = try readExact(from: reader, count: 2)
            let pathLen = Int(try readLittleEndian(UInt16.self, from: pathLenData, at: 0))
            guard pathLen > 0, pathLen <= maxPathUTF8Bytes else {
                throw BookArchiveCodecError.pathTooLong(pathLen)
            }
            let pathData = try readExact(from: reader, count: pathLen)
            guard let relPath = String(data: pathData, encoding: .utf8),
                  YuTingPathSafety.isSafeRelativePath(relPath) else {
                throw BookArchiveCodecError.unsafeRelativePath(String(data: pathData, encoding: .utf8) ?? "")
            }
            guard seenPaths.insert(relPath).inserted else {
                throw BookArchiveCodecError.duplicateRelativePath(relPath)
            }

            let sizeData = try readExact(from: reader, count: 8)
            let fileLen = try readLittleEndian(UInt64.self, from: sizeData, at: 0)
            guard fileLen <= maxSingleFileBytes else {
                throw BookArchiveCodecError.fileSizeExceeded(fileLen)
            }
            readBytes += UInt64(2 + pathLen + 8)

            let targetFile = stagingDir.appendingPathComponent(relPath)
            guard YuTingPathSafety.isDescendant(targetFile, ofRoot: stagingDir) else {
                throw BookArchiveCodecError.unsafeRelativePath(relPath)
            }
            try fm.createDirectory(at: targetFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: targetFile.path, contents: nil)
            let writer = try FileHandle(forWritingTo: targetFile)
            defer { try? writer.close() }

            var remaining = fileLen
            while remaining > 0 {
                let toRead = Int(min(UInt64(chunkSize), remaining))
                let chunk = try readExact(from: reader, count: toRead)
                try writer.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
                readBytes += UInt64(chunk.count)
                progress?(min(1.0, Double(readBytes) / Double(safeTotal)))
            }
        }
    }
}

/// P2P 传书接收端严格完成栅栏：
/// - 必须同时满足 `completedSignalReceived == true` 且去重后已到达文件数 `>= expectedFiles`；
/// - 同一相对路径重复送达不使进度虚增；一旦 `consumeFinalizeTriggerIfReady()` 返回 `true`，后续永久返回 `false`。
public struct P2PReceiveCompletionGate: Equatable, Sendable {
    public let expectedFiles: Int
    public private(set) var completedSignalReceived: Bool = false
    public private(set) var finishedFiles: Set<String> = []
    public private(set) var hasFinalized: Bool = false

    public init(expectedFiles: Int) {
        self.expectedFiles = max(0, expectedFiles)
    }

    public mutating func markFileFinished(relativePath: String) {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        finishedFiles.insert(trimmed)
    }

    public mutating func markCompletedSignal() {
        completedSignalReceived = true
    }

    public mutating func consumeFinalizeTriggerIfReady() -> Bool {
        guard completedSignalReceived,
              finishedFiles.count >= expectedFiles,
              !hasFinalized else {
            return false
        }
        hasFinalized = true
        return true
    }
}
