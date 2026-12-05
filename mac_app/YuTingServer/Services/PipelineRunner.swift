import Darwin
import Foundation

struct EnvironmentStatus: Equatable, Sendable {
    let pipelineDirExists: Bool
    let venvAudiobookExists: Bool
    let uvExists: Bool
    let ffmpegExists: Bool
    let ffprobeExists: Bool

    var canRunPipeline: Bool {
        pipelineDirExists && (venvAudiobookExists || uvExists) && ffmpegExists && ffprobeExists
    }
}

final class PipelineRunner: @unchecked Sendable {
    struct Callbacks: Sendable {
        var onLog: @Sendable (String) -> Void
        var onProgress: @Sendable (PipelineProgress) -> Void
        var onLibraryChanged: @Sendable () -> Void
        var onFinished: @Sendable (Int32, Bool, PipelineTaskKind) -> Void
    }

    private let ioQueue = DispatchQueue(label: "com.gdy.yuting.server.pipeline-io")
    private var currentProcess: Process?
    private var lineBuffer = Data()
    private var activeTaskKind: PipelineTaskKind?
    private var activeBookId: String = ""
    private var activeChapterId: String = ""
    private var wasCancelled: Bool = false

    static func checkEnvironment(config: PipelineConfig) -> EnvironmentStatus {
        let fm = FileManager.default
        let pipelineURL = URL(fileURLWithPath: config.pipelineDir)
        let venvCLI = environment(for: pipelineURL).appendingPathComponent("bin/audiobook").path
        return EnvironmentStatus(
            pipelineDirExists: fm.fileExists(atPath: pipelineURL.appendingPathComponent("pyproject.toml").path),
            venvAudiobookExists: fm.isExecutableFile(atPath: venvCLI),
            uvExists: fm.isExecutableFile(atPath: config.uvPath),
            ffmpegExists: findExecutable("ffmpeg") != nil,
            ffprobeExists: findExecutable("ffprobe") != nil
        )
    }

    private static func isBundled(_ pipeline: URL) -> Bool {
        pipeline.standardizedFileURL.path == PipelineConfig.bundledPipeline?.standardizedFileURL.path
    }

    private static func environment(for pipeline: URL) -> URL {
        if isBundled(pipeline) {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
            return PipelineConfig.supportDirectory.appendingPathComponent("PipelineEnvironments/\(version)-\(build)")
        }
        return pipeline.appendingPathComponent(".venv")
    }

    private static func findExecutable(_ name: String) -> String? {
        let searchPaths = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "\(NSHomeDirectory())/.local/bin/\(name)",
            "/usr/bin/\(name)",
        ]
        let fm = FileManager.default
        return searchPaths.first(where: { fm.isExecutableFile(atPath: $0) })
    }

    func isRunning() -> Bool {
        ioQueue.sync { currentProcess?.isRunning == true }
    }

    func run(
        kind: PipelineTaskKind,
        bookId: String,
        subcommandArgs: [String],
        config: PipelineConfig,
        callbacks: Callbacks
    ) -> Bool {
        ioQueue.sync {
            if currentProcess?.isRunning == true {
                return false
            }

            let fm = FileManager.default
            let pipelineURL = URL(fileURLWithPath: config.pipelineDir)
            let environment = Self.environment(for: pipelineURL)
            let venvCLI = environment.appendingPathComponent("bin/audiobook").path
            let bundled = Self.isBundled(pipelineURL)

            let executablePath: String
            let finalArgs: [String]
            if fm.isExecutableFile(atPath: venvCLI) {
                executablePath = venvCLI
                finalArgs = subcommandArgs
            } else if fm.isExecutableFile(atPath: config.uvPath) {
                executablePath = config.uvPath
                finalArgs = (bundled ? ["run", "--locked", "--no-editable", "audiobook"] : ["run", "audiobook"])
                    + subcommandArgs
            } else {
                callbacks.onLog("[错误] 未找到 audiobook 可执行文件（\(venvCLI)）或 uv（\(config.uvPath)）")
                callbacks.onFinished(-1, false, kind)
                return false
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = finalArgs
            process.currentDirectoryURL = pipelineURL

            var env = ProcessInfo.processInfo.environment
            let extraPath = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            if let old = env["PATH"], !old.isEmpty {
                env["PATH"] = "\(extraPath):\(old)"
            } else {
                env["PATH"] = extraPath
            }
            env["PYTHONUNBUFFERED"] = "1"
            if bundled {
                env["UV_PROJECT_ENVIRONMENT"] = environment.path
                env["PYTHONDONTWRITEBYTECODE"] = "1"
            }
            process.environment = env

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            self.lineBuffer.removeAll(keepingCapacity: false)
            self.activeTaskKind = kind
            self.activeBookId = bookId
            self.activeChapterId = ""
            self.wasCancelled = false
            self.currentProcess = process

            callbacks.onLog("▶ 启动任务：\(kind.rawValue) [\(bookId)]")
            let logArgs = finalArgs.enumerated().map { index, argument in
                index > 0 && finalArgs[index - 1] == "--llm-api-key" ? "[已隐藏]" : argument
            }
            callbacks.onLog("$ \(URL(fileURLWithPath: executablePath).lastPathComponent) \(logArgs.joined(separator: " "))")

            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard let self, !data.isEmpty else { return }
                self.ioQueue.async {
                    self.consumeChunk(data, callbacks: callbacks)
                }
            }

            process.terminationHandler = { [weak self] proc in
                guard let self else { return }
                pipe.fileHandleForReading.readabilityHandler = nil
                let trailing = pipe.fileHandleForReading.readDataToEndOfFile()
                self.ioQueue.async {
                    if !trailing.isEmpty {
                        self.consumeChunk(trailing, callbacks: callbacks)
                    }
                    self.flushRemainingBuffer(callbacks: callbacks)
                    let exitCode = proc.terminationStatus
                    let cancelled = self.wasCancelled
                    self.currentProcess = nil
                    self.activeTaskKind = nil
                    self.wasCancelled = false
                    callbacks.onFinished(exitCode, cancelled, kind)
                }
            }

            do {
                if bundled {
                    try fm.createDirectory(at: environment.deletingLastPathComponent(), withIntermediateDirectories: true)
                }
                try process.run()
                return true
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                self.currentProcess = nil
                self.activeTaskKind = nil
                self.wasCancelled = false
                callbacks.onLog("[错误] 进程启动失败：\(error.localizedDescription)")
                callbacks.onFinished(-1, false, kind)
                return false
            }
        }
    }

    func cancel() {
        ioQueue.async {
            guard let proc = self.currentProcess, proc.isRunning else { return }
            self.wasCancelled = true
            let pid = proc.processIdentifier
            proc.terminate()
            self.ioQueue.asyncAfter(deadline: .now() + 2.0) { [weak proc] in
                if let proc, proc.isRunning {
                    Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }

    private func consumeChunk(_ data: Data, callbacks: Callbacks) {
        lineBuffer.append(data)
        while let newlineIndex = lineBuffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let lineData = lineBuffer.subdata(in: 0..<newlineIndex)
            lineBuffer.removeSubrange(0...newlineIndex)
            if let text = String(data: lineData, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    handleLogLine(trimmed, callbacks: callbacks)
                }
            }
        }
    }

    private func flushRemainingBuffer(callbacks: Callbacks) {
        guard !lineBuffer.isEmpty else { return }
        if let text = String(data: lineBuffer, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                handleLogLine(trimmed, callbacks: callbacks)
            }
        }
        lineBuffer.removeAll(keepingCapacity: false)
    }

    private static func shouldSuppressNoiseLine(_ line: String) -> Bool {
        if line.contains("multiprocessing/resource_tracker.py") { return true }
        if line.contains("UserWarning: resource_tracker") { return true }
        if line.trimmingCharacters(in: .whitespaces) == "warnings.warn(" { return true }
        return false
    }

    private func handleLogLine(_ line: String, callbacks: Callbacks) {
        if Self.shouldSuppressNoiseLine(line) {
            return
        }
        callbacks.onLog(line)
        guard let kind = activeTaskKind else { return }

        if let cid = Self.matchChapterStart(line) {
            activeChapterId = cid
            callbacks.onProgress(
                PipelineProgress(
                    taskKind: kind,
                    bookId: activeBookId,
                    chapterId: cid,
                    current: 0,
                    total: 0,
                    previewText: "正在加载或准备章节 \(cid)..."
                )
            )
            return
        }

        if let (cid, cur, tot, preview) = Self.matchSentenceProgress(line) {
            activeChapterId = cid
            callbacks.onProgress(
                PipelineProgress(
                    taskKind: kind,
                    bookId: activeBookId,
                    chapterId: cid,
                    current: cur,
                    total: tot,
                    previewText: preview
                )
            )
            return
        }

        if Self.matchChapterComplete(line) != nil || line.hasPrefix("使用作者公开原声：") {
            callbacks.onLibraryChanged()
        }
    }

    private static func matchChapterStart(_ line: String) -> String? {
        let prefix = "=== 开始合成章节："
        let suffix = " ==="
        guard line.hasPrefix(prefix), line.hasSuffix(suffix) else { return nil }
        return String(line.dropFirst(prefix.count).dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
    }

    private static func matchChapterComplete(_ line: String) -> String? {
        let prefix = "=== 完成 "
        guard line.hasPrefix(prefix), let colon = line.firstIndex(of: ":") else { return nil }
        let start = line.index(line.startIndex, offsetBy: prefix.count)
        guard start < colon else { return nil }
        return String(line[start..<colon]).trimmingCharacters(in: .whitespaces)
    }

    private static func matchSentenceProgress(_ line: String) -> (String, Int, Int, String)? {
        // 匹配格式：[03_ch01] 12/317 (3%) - 文本预览...
        guard let openBracket = line.firstIndex(of: "["),
              let closeBracket = line[openBracket...].firstIndex(of: "]") else {
            return nil
        }
        let cid = String(line[line.index(after: openBracket)..<closeBracket])
        let rest = line[line.index(after: closeBracket)...].trimmingCharacters(in: .whitespaces)
        guard let slash = rest.firstIndex(of: "/"),
              let spaceAfterTotal = rest[slash...].firstIndex(of: " "),
              let current = Int(rest[..<slash]),
              let total = Int(rest[rest.index(after: slash)..<spaceAfterTotal]) else {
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
