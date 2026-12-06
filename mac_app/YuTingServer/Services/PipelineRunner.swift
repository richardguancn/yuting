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
    private var splitter = LineChunkSplitter()
    private var router = PipelineEventRouter()
    private var activeTaskKind: PipelineTaskKind?
    private var activeBookId: String = ""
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
                callbacks.onLog(String(localized: "[错误] 未找到 audiobook 可执行文件（\(venvCLI)）或 uv（\(config.uvPath)）"))
                return false
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = finalArgs
            process.currentDirectoryURL = pipelineURL

            var env = ProcessInfo.processInfo.environment
            let extraPath = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            env["PATH"] = (env["PATH"].map { $0.isEmpty ? extraPath : "\(extraPath):\($0)" }) ?? extraPath
            env["PYTHONUNBUFFERED"] = "1"
            env["YUTING_LANG"] = Self.resolvedPipelineLanguage()
            env["YUTING_EVENTS"] = "1"
            if bundled {
                env["UV_PROJECT_ENVIRONMENT"] = environment.path
                env["PYTHONDONTWRITEBYTECODE"] = "1"
            }
            process.environment = env

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            self.splitter = LineChunkSplitter()
            self.router.reset()
            self.activeTaskKind = kind
            self.activeBookId = bookId
            self.wasCancelled = false
            self.currentProcess = process

            let hiddenMask = String(localized: "[已隐藏]")
            callbacks.onLog(String(localized: "▶ 启动任务：\(kind.displayName) [\(bookId)]"))
            let logArgs = finalArgs.enumerated().map { index, argument in
                index > 0 && finalArgs[index - 1] == "--llm-api-key" ? hiddenMask : argument
            }
            callbacks.onLog("$ \(URL(fileURLWithPath: executablePath).lastPathComponent) \(logArgs.joined(separator: " "))")

            // 所有 pipe 读取与 EOF 收尾严格串行于 ioQueue，消除并发读撕裂 UTF-8 与乱序回调
            let readHandle = pipe.fileHandleForReading
            readHandle.readabilityHandler = { [weak self] handle in
                self?.ioQueue.async { [weak self] in
                    guard let self else { return }
                    let data = handle.availableData
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                        return
                    }
                    self.consumeChunk(data, callbacks: callbacks)
                }
            }

            process.terminationHandler = { [weak self] proc in
                self?.ioQueue.async { [weak self] in
                    guard let self else { return }
                    readHandle.readabilityHandler = nil
                    let trailing = readHandle.readDataToEndOfFile()
                    if !trailing.isEmpty {
                        self.consumeChunk(trailing, callbacks: callbacks)
                    }
                    for line in self.splitter.finishRemaining() {
                        self.handleLogLine(line, callbacks: callbacks)
                    }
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
                readHandle.readabilityHandler = nil
                self.currentProcess = nil
                self.activeTaskKind = nil
                self.wasCancelled = false
                callbacks.onLog(String(localized: "[错误] 进程启动失败：\(error.localizedDescription)"))
                return false
            }
        }
    }

    func cancel() {
        ioQueue.async {
            guard let proc = self.currentProcess, proc.isRunning else { return }
            self.wasCancelled = true
            let rootPid = proc.processIdentifier
            let pids = Self.collectProcessTree(root: rootPid)
            // 自底向上发送 SIGTERM，防止 uv/Python/ffmpeg 子孙进程残留孤儿占用 GPU/内存
            for pid in pids.reversed() {
                Darwin.kill(pid, SIGTERM)
            }
            self.ioQueue.asyncAfter(deadline: .now() + 2.0) {
                for pid in Self.collectProcessTree(root: rootPid).reversed() {
                    Darwin.kill(pid, SIGKILL)
                }
                if proc.isRunning {
                    Darwin.kill(rootPid, SIGKILL)
                }
            }
        }
    }

    private static func collectProcessTree(root: pid_t) -> [pid_t] {
        var result: [pid_t] = []
        var stack: [pid_t] = [root]
        var visited = Set<pid_t>()

        while let pid = stack.popLast() {
            guard pid > 0, visited.insert(pid).inserted else { continue }
            result.append(pid)
            var count = proc_listchildpids(pid, nil, 0)
            if count > 0 {
                let capacity = Int(count) / MemoryLayout<pid_t>.size + 16
                var children = [pid_t](repeating: 0, count: capacity)
                count = proc_listchildpids(pid, &children, Int32(capacity * MemoryLayout<pid_t>.size))
                let actual = Int(count) / MemoryLayout<pid_t>.size
                for i in 0..<max(0, min(actual, capacity)) where children[i] > 0 {
                    stack.append(children[i])
                }
            }
        }
        return result
    }

    private func consumeChunk(_ data: Data, callbacks: Callbacks) {
        for rawLine in splitter.append(data) {
            handleLogLine(rawLine, callbacks: callbacks)
        }
    }

    private func handleLogLine(_ rawLine: String, callbacks: Callbacks) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let kind = activeTaskKind
        let actions = router.process(line: trimmed, hasActiveTask: kind != nil)
        for action in actions {
            switch action {
            case .ignoreNoise:
                break
            case .logOnly(let text):
                callbacks.onLog(text)
            case .chapterStart(let cid):
                guard let kind else { break }
                callbacks.onProgress(PipelineProgress(
                    taskKind: kind,
                    bookId: activeBookId,
                    chapterId: cid,
                    current: 0,
                    total: 0,
                    previewText: String(localized: "正在加载或准备章节 \(cid)...")
                ))
            case .sentenceProgress(let cid, let cur, let tot, let preview):
                guard let kind else { break }
                callbacks.onProgress(PipelineProgress(
                    taskKind: kind,
                    bookId: activeBookId,
                    chapterId: cid,
                    current: cur,
                    total: tot,
                    previewText: preview
                ))
            case .libraryChanged:
                callbacks.onLibraryChanged()
            }
        }
    }

    private static func resolvedPipelineLanguage() -> String {
        let saved = AppLanguage.saved
        if saved != .system {
            return saved.rawValue
        }
        let raw = Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "zh-Hans"
        let lower = raw.lowercased()
        if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") || lower.hasPrefix("zh-mo") {
            return "zh-Hant"
        }
        if lower.hasPrefix("zh") { return "zh-Hans" }
        if lower.hasPrefix("pt") { return "pt-BR" }
        for lang in ["en", "ja", "ko", "es", "fr", "de", "it"] where lower.hasPrefix(lang) {
            return lang
        }
        return "en"
    }
}
