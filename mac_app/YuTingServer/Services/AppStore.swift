import AppKit
import Foundation
import ServiceManagement

@MainActor
final class AppStore: ObservableObject {
    @Published var config: PipelineConfig {
        didSet {
            scheduleConfigPersistAndCheck(old: oldValue)
        }
    }

    @Published private(set) var serverState: LocalHTTPServer.State = .stopped
    @Published private(set) var lanAddresses: [NetworkInterfaceAddress] = []
    @Published private(set) var books: [LocalBookSummary] = []
    @Published private(set) var resumableBookIds: Set<String> = []
    @Published private(set) var sourceAvailableBookIds: Set<String> = []
    @Published private(set) var requestLogs: [RequestLogEntry] = []
    @Published private(set) var environmentStatus: EnvironmentStatus
    @Published private(set) var cachedModels: [String] = []

    @Published private(set) var isRunningTask: Bool = false
    @Published private(set) var taskProgress: PipelineProgress?
    @Published private(set) var taskLogs: [TaskLogLine] = []
    @Published private(set) var lastTaskSummary: String?
    @Published private(set) var liveSynthesis: LiveSynthesisSession?

    @Published var launchAtLoginEnabled: Bool = false
    @Published var launchAtLoginMessage: String?
    @Published var appLanguage: AppLanguage {
        didSet {
            guard appLanguage != oldValue else { return }
            AppLanguage.apply(appLanguage)
            needsLanguageRestart = true
        }
    }
    @Published private(set) var needsLanguageRestart: Bool = false

    private let httpServer: LocalHTTPServer
    private let networkResolver = NetworkAddressResolver()
    private let pipelineRunner = PipelineRunner()
    private var overridePortForSession: Int?
    private var taskGeneration: UInt64 = 0
    private var reloadGeneration: UInt64 = 0
    private var nextLogId: UInt64 = 0
    private var pendingLogLines: [String] = []
    private var logFlushTask: Task<Void, Never>?
    private var configSaveTask: Task<Void, Never>?

    private struct SavedSynthesis: Codable {
        let id: UUID
        let chapterIds: [String]
        let options: [String]
    }

    init() {
        let initialConfig = ConfigStorage.load()
        self.config = initialConfig
        self.appLanguage = AppLanguage.saved
        self.environmentStatus = EnvironmentStatus(
            pipelineDirExists: false,
            venvAudiobookExists: false,
            uvExists: false,
            ffmpegExists: false,
            ffprobeExists: false
        )
        self.httpServer = LocalHTTPServer(audiobooksDir: URL(fileURLWithPath: initialConfig.audiobooksDir))
        self.overridePortForSession = Self.parsePortArgument()

        refreshLaunchAtLoginState()
        bindServerCallbacks()
        startNetworkMonitoring()

        if initialConfig.autoStartServer {
            startServer()
        }

        // 异步执行启动扫盘、环境探测与 HuggingFace 缓存扫描，消除冷启动主线程阻塞
        updateEnvironmentStatus()
        refreshCachedModels()
        reloadBooks()
    }

    var effectivePort: Int {
        overridePortForSession ?? config.port
    }

    var isServerRunning: Bool {
        if case .running = serverState { return true }
        return false
    }

    var primaryConnectURL: String {
        let ip = lanAddresses.first?.ip ?? "127.0.0.1"
        return "http://\(ip):\(effectivePort)"
    }

    var localConnectURL: String {
        "http://127.0.0.1:\(effectivePort)"
    }

    func startServer(clearOverridePort: Bool = false) {
        if clearOverridePort {
            overridePortForSession = nil
        }
        httpServer.updateAudiobooksDir(URL(fileURLWithPath: config.audiobooksDir))
        httpServer.start(port: effectivePort)
    }

    func stopServer() {
        httpServer.stop()
    }

    func restartServer() {
        startServer(clearOverridePort: true)
        reloadBooks()
    }

    func shutdown() {
        logFlushTask?.cancel()
        configSaveTask?.cancel()
        ConfigStorage.save(config)
        pipelineRunner.cancel()
        httpServer.stop()
        networkResolver.stopMonitoring()
    }

    func relaunchApp() {
        shutdown()
        let appURL = Bundle.main.bundleURL
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, _ in
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
    }

    func reloadBooks(forceRescan: Bool = false) {
        if forceRescan {
            BookScanner.invalidateCache()
        }
        reloadGeneration &+= 1
        let gen = reloadGeneration
        let dirURL = URL(fileURLWithPath: config.audiobooksDir)
        Task.detached(priority: .userInitiated) {
            let scanned = BookScanner.scanForUI(audiobooksDir: dirURL)
            let fm = FileManager.default
            var resumable = Set<String>()
            var sources = Set<String>()
            let decoder = JSONDecoder()

            for book in scanned {
                let taskURL = book.bookDirURL.appendingPathComponent(".cache_wav/synthesis-task.json")
                if let data = try? Data(contentsOf: taskURL),
                   let saved = try? decoder.decode(SavedSynthesis.self, from: data),
                   !Set(saved.chapterIds).isDisjoint(with: book.dto.chapters.map(\.id)) {
                    resumable.insert(book.id)
                }
                if let src = book.sourceFile,
                   URL(fileURLWithPath: src).pathExtension.lowercased() == "epub",
                   fm.fileExists(atPath: src) {
                    sources.insert(book.id)
                }
            }

            await MainActor.run { [weak self] in
                guard let self, self.reloadGeneration == gen else { return }
                self.books = scanned
                self.resumableBookIds = resumable
                self.sourceAvailableBookIds = sources
            }
        }
    }

    func refreshCachedModels() {
        Task.detached(priority: .utility) {
            let models = PipelineConfig.discoverCachedHuggingFaceModels()
            await MainActor.run { [weak self] in
                self?.cachedModels = models
            }
        }
    }

    func updateEnvironmentStatus() {
        let snapshot = config
        Task.detached(priority: .userInitiated) {
            let status = PipelineRunner.checkEnvironment(config: snapshot)
            await MainActor.run { [weak self] in
                self?.environmentStatus = status
            }
        }
    }

    func clearRequestLogs() {
        requestLogs.removeAll()
    }

    func clearTaskLogs() {
        pendingLogLines.removeAll()
        taskLogs.removeAll()
        lastTaskSummary = nil
    }

    func copyToPasteboard(_ value: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
    }

    func openAudiobooksInFinder() {
        let url = URL(fileURLWithPath: config.audiobooksDir)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    func openBookInFinder(_ book: LocalBookSummary) {
        NSWorkspace.shared.open(book.bookDirURL)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginState()
        } catch {
            refreshLaunchAtLoginState()
            launchAtLoginMessage = String(localized: "无法更新开机自启设置：\(error.localizedDescription)（若从临时构建目录运行，请先安装至“应用程序”目录）")
        }
    }

    func refreshLaunchAtLoginState() {
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    func canResumeSynthesis(for book: LocalBookSummary) -> Bool {
        resumableBookIds.contains(book.id)
    }

    func hasAvailableSourceEpub(for book: LocalBookSummary) -> Bool {
        sourceAvailableBookIds.contains(book.id)
    }

    // MARK: - 管线任务调度

    func importBook(
        sourceURL: URL,
        bookId: String,
        authorGender: String,
        refLang: String,
        autoGenerateIntro: Bool,
        refreshSource: Bool = false,
        onSuccess: (@MainActor @Sendable (String) -> Void)? = nil
    ) {
        let cleanId = bookId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard YuTingPathSafety.isValidBookId(cleanId) else {
            appendTaskLog(String(localized: "书目目录 ID 只允许使用字母、数字、点、下划线和连字符，且不能以符号开头或包含 ..。"))
            return
        }

        let bookDir = URL(fileURLWithPath: config.audiobooksDir).appendingPathComponent(cleanId)
        var args = [
            "parse",
            "--source", sourceURL.path,
            "--book-dir", bookDir.path,
            "--author-gender", authorGender,
        ]
        if let helper = Bundle.main.executableURL {
            args += ["--native-helper", helper.path]
        }
        if refreshSource {
            args.append("--refresh-source")
        }
        if !refLang.isEmpty {
            args += ["--ref-lang", refLang]
        }
        if autoGenerateIntro {
            args.append("--auto-intro")
            args += llmArgs()
        }
        args += commonModelArgs(targetLanguage: "chinese")

        launchPipelineTask(kind: .parse, bookId: cleanId, args: args) { [weak self] exitCode in
            guard let self else { return }
            self.reloadBooks(forceRescan: true)
            if exitCode == 0 {
                onSuccess?(cleanId)
            }
        }
    }

    func generateIntro(
        for book: LocalBookSummary,
        authorGenderOverride: String? = nil,
        force: Bool = true,
        onDone: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        var args = [
            "generate-intro",
            "--book-dir", book.bookDirURL.path,
            "--author-gender", authorGenderOverride ?? book.dto.authorGender,
        ]
        if let src = book.sourceFile, URL(fileURLWithPath: src).pathExtension.lowercased() == "epub",
           FileManager.default.fileExists(atPath: src) {
            args += ["--epub", src]
        }
        if force {
            args.append("--force")
        }
        args += llmArgs()

        launchPipelineTask(kind: .generateIntro, bookId: book.dto.bookId, args: args) { [weak self] code in
            self?.reloadBooks(forceRescan: true)
            onDone?(code == 0)
        }
    }

    func syncIntro(
        for book: LocalBookSummary,
        onDone: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        let args = [
            "sync-intro",
            "--book-dir", book.bookDirURL.path,
        ]
        launchPipelineTask(kind: .syncIntro, bookId: book.dto.bookId, args: args) { [weak self] code in
            self?.reloadBooks(forceRescan: true)
            onDone?(code == 0)
        }
    }

    func loadIntroScripts(for book: LocalBookSummary) -> (author: IntroScriptDoc, overview: IntroScriptDoc) {
        let scriptsDir = book.bookDirURL.appendingPathComponent("scripts", isDirectory: true)
        let decoder = JSONDecoder()

        let authorDoc = (try? Data(contentsOf: scriptsDir.appendingPathComponent("author_intro.json")))
            .flatMap { try? decoder.decode(IntroScriptDoc.self, from: $0) }
            ?? IntroScriptDoc(
                title: String(localized: "作者简介：\(book.dto.author)"),
                authorGender: book.dto.authorGender,
                refLang: "",
                sources: [],
                paragraphs: [
                    IntroParagraphDraft(kind: "heading", text: String(localized: "导读一 作者简介与写作背景：\(book.dto.author)")),
                    IntroParagraphDraft(kind: "body", text: String(localized: "在正式进入《\(book.dto.title)》之前，我们先认识本书的作者\(book.dto.author)及本书的写作背景。")),
                ]
            )

        let overviewDoc = (try? Data(contentsOf: scriptsDir.appendingPathComponent("book_overview.json")))
            .flatMap { try? decoder.decode(IntroScriptDoc.self, from: $0) }
            ?? IntroScriptDoc(
                title: String(localized: "全书概览：《\(book.dto.title)》"),
                authorGender: nil,
                refLang: nil,
                sources: nil,
                paragraphs: [
                    IntroParagraphDraft(kind: "heading", text: String(localized: "导读二 全书概览：《\(book.dto.title)》")),
                    IntroParagraphDraft(kind: "body", text: String(localized: "《\(book.dto.title)》由\(book.dto.author)所著，本节为您梳理全书核心主线与各章节结构。")),
                ]
            )

        return (authorDoc, overviewDoc)
    }

    func saveIntroScripts(
        for book: LocalBookSummary,
        author: IntroScriptDoc,
        overview: IntroScriptDoc,
        onDone: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        let scriptsDir = book.bookDirURL.appendingPathComponent("scripts", isDirectory: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]

        var cleanAuthor = author
        cleanAuthor.paragraphs = author.paragraphs.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        var cleanOverview = overview
        cleanOverview.paragraphs = overview.paragraphs.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        do {
            try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
            let authorData = try encoder.encode(cleanAuthor)
            try authorData.write(to: scriptsDir.appendingPathComponent("author_intro.json"), options: .atomic)
            let overviewData = try encoder.encode(cleanOverview)
            try overviewData.write(to: scriptsDir.appendingPathComponent("book_overview.json"), options: .atomic)
        } catch {
            appendTaskLog(String(localized: "[错误] 保存导读文稿失败：\(error.localizedDescription)"))
            onDone?(false)
            return
        }

        syncIntro(for: book, onDone: onDone)
    }

    @discardableResult
    func synthesizeBook(
        book: LocalBookSummary,
        chapterIds: [String],
        voiceMode: SynthesisVoiceMode = .authorPreferred,
        speakerOverride: String? = nil,
        refAudioOverride: String? = nil,
        missingOnly: Bool = false
    ) -> LiveSynthesisSession? {
        guard !isRunningTask else { return nil }

        let requested = chapterIds.isEmpty
            ? book.dto.chapters.filter { $0.sentenceCount > 0 }.map(\.id)
            : chapterIds
        var options = [
            "--mode", voiceMode.rawValue,
            "--progress-every", "1",
            "--batch-size", "\(max(1, config.batchSize))",
        ]
        if missingOnly {
            options.append("--missing-only")
        }
        options += buildVoiceOptions(
            voiceMode: voiceMode,
            speakerOverride: speakerOverride,
            refAudioOverride: refAudioOverride
        )
        options += commonModelArgs(targetLanguage: "chinese")
        return startSynthesis(SavedSynthesis(id: UUID(), chapterIds: requested, options: options), book: book)
    }

    func resumeSynthesis(for book: LocalBookSummary) {
        guard !isRunningTask, let task = savedSynthesis(for: book) else { return }
        startSynthesis(task, book: book)
    }

    private func synthesisTaskURL(for book: LocalBookSummary) -> URL {
        book.bookDirURL.appendingPathComponent(".cache_wav/synthesis-task.json")
    }

    private func savedSynthesis(for book: LocalBookSummary) -> SavedSynthesis? {
        guard let data = try? Data(contentsOf: synthesisTaskURL(for: book)) else { return nil }
        return try? JSONDecoder().decode(SavedSynthesis.self, from: data)
    }

    @discardableResult
    private func startSynthesis(_ task: SavedSynthesis, book: LocalBookSummary) -> LiveSynthesisSession? {
        let available = Set(book.dto.chapters.map(\.id))
        let requested = task.chapterIds.filter { available.contains($0) }
        guard !requested.isEmpty else { return nil }
        let taskURL = synthesisTaskURL(for: book)
        let session: LiveSynthesisSession
        do {
            session = try LiveSynthesisSession(bookId: book.id, chapterIds: Set(requested))
            try FileManager.default.createDirectory(at: taskURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(task).write(to: taskURL, options: .atomic)
            resumableBookIds.insert(book.id)
        } catch {
            appendTaskLog(String(localized: "无法保存合成任务：\(error.localizedDescription)"))
            return nil
        }

        let args = [
            "synthesize", "--book-dir", book.bookDirURL.path,
            "--chapters", requested.joined(separator: ","),
            "--task-id", task.id.uuidString,
            "--live-playback-dir", session.directory.path,
        ] + task.options
        let started = launchPipelineTask(kind: .synthesize, bookId: book.dto.bookId, args: args) { [weak self] code in
            if code == 0 {
                try? FileManager.default.removeItem(at: taskURL)
            }
            session.finished = true
            self?.liveSynthesis = nil
            self?.reloadBooks(forceRescan: true)
        }
        guard started else {
            try? FileManager.default.removeItem(at: taskURL)
            resumableBookIds.remove(book.id)
            return nil
        }
        liveSynthesis = session
        return session
    }

    func findPublicAuthorVoice(for book: LocalBookSummary) {
        launchPipelineTask(
            kind: .findAuthorVoice,
            bookId: book.id,
            args: ["find-author-voice", "--book-dir", book.bookDirURL.path]
        ) { [weak self] _ in
            self?.reloadBooks(forceRescan: true)
        }
    }

    func sampleVoices(
        book: LocalBookSummary,
        voiceMode: SynthesisVoiceMode = .authorPreferred,
        speakerOverride: String? = nil,
        refAudioOverride: String? = nil
    ) {
        var args = [
            "sample-voices",
            "--book-dir", book.bookDirURL.path,
            "--author-gender", book.dto.authorGender,
        ]
        if voiceMode == .preset {
            args += ["--mode", voiceMode.rawValue]
        }
        args += buildVoiceOptions(
            voiceMode: voiceMode,
            speakerOverride: speakerOverride,
            refAudioOverride: refAudioOverride
        )
        args += commonModelArgs(targetLanguage: config.targetLanguage)

        launchPipelineTask(kind: .sampleVoices, bookId: book.dto.bookId, args: args) { [weak self] exitCode in
            if exitCode == 0 {
                let sampleDir = book.bookDirURL.appendingPathComponent("voice_samples")
                if FileManager.default.fileExists(atPath: sampleDir.path) {
                    NSWorkspace.shared.open(sampleDir)
                }
            }
            self?.reloadBooks(forceRescan: true)
        }
    }

    func verifyBook(_ book: LocalBookSummary) {
        let args = [
            "verify",
            "--book-dir", book.bookDirURL.path,
            "--no-audio",
        ]
        launchPipelineTask(kind: .verify, bookId: book.dto.bookId, args: args) { [weak self] _ in
            self?.reloadBooks(forceRescan: true)
        }
    }

    func cancelCurrentTask() {
        pipelineRunner.cancel()
        appendTaskLog(String(localized: "[提示] 已请求终止当前任务..."))
    }

    // MARK: - 内部辅助

    private func buildVoiceOptions(
        voiceMode: SynthesisVoiceMode,
        speakerOverride: String?,
        refAudioOverride: String?
    ) -> [String] {
        var opts: [String] = []
        let speaker = (speakerOverride ?? config.defaultSpeaker).trimmingCharacters(in: .whitespaces)
        if !speaker.isEmpty {
            opts += ["--speaker", speaker]
        }
        if voiceMode == .authorPreferred, let ref = refAudioOverride?.trimmingCharacters(in: .whitespaces), !ref.isEmpty {
            opts += ["--ref-audio", ref]
        }
        return opts
    }

    private func llmArgs() -> [String] {
        var args: [String] = []
        let base = config.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = config.llmAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = config.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.isEmpty { args += ["--llm-base-url", base] }
        if !key.isEmpty { args += ["--llm-api-key", key] }
        if !model.isEmpty { args += ["--llm-model", model] }
        return args
    }

    private func commonModelArgs(targetLanguage: String) -> [String] {
        var args = ["--tts-engine", config.ttsEngine.rawValue]
        let customModel = config.customVoiceModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cloneModel = config.voiceCloneModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !customModel.isEmpty {
            args += ["--custom-model", customModel]
        }
        if !cloneModel.isEmpty {
            args += ["--clone-model", cloneModel]
        }
        args += [
            "--clone-strategy", config.cloneStrategy,
            "--target-lang", targetLanguage,
            "--temperature", String(format: "%.2f", config.temperature),
            "--top-p", String(format: "%.2f", config.topP),
            "--repetition-penalty", String(format: "%.2f", config.repetitionPenalty),
        ]
        return args
    }

    @discardableResult
    private func launchPipelineTask(
        kind: PipelineTaskKind,
        bookId: String,
        args: [String],
        onDone: (@MainActor (Int32) -> Void)? = nil
    ) -> Bool {
        guard !isRunningTask else {
            appendTaskLog(String(localized: "[提示] 已有任务正在执行，请等待完成或先停止当前任务。"))
            onDone?(-1)
            return false
        }

        taskGeneration &+= 1
        let gen = taskGeneration
        isRunningTask = true
        lastTaskSummary = nil
        taskProgress = PipelineProgress(
            taskKind: kind,
            bookId: bookId,
            chapterId: "",
            current: 0,
            total: 0,
            previewText: String(localized: "正在初始化...")
        )

        let callbacks = PipelineRunner.Callbacks(
            onLog: { [weak self] line in
                Task { @MainActor in
                    self?.enqueueTaskLog(line)
                }
            },
            onProgress: { [weak self] prog in
                Task { @MainActor in
                    guard let self, self.taskGeneration == gen else { return }
                    self.taskProgress = prog
                }
            },
            onLibraryChanged: { [weak self] in
                Task { @MainActor in
                    self?.reloadBooks(forceRescan: false)
                }
            },
            onFinished: { [weak self] code, cancelled, finishedKind in
                Task { @MainActor in
                    guard let self, self.taskGeneration == gen else { return }
                    self.flushPendingTaskLogs()
                    self.isRunningTask = false
                    self.taskProgress = nil
                    if cancelled {
                        self.lastTaskSummary = String(localized: "\(finishedKind.displayName) 已停止")
                        self.appendTaskLog(String(localized: "■ 已手动停止任务"))
                    } else if code == 0 {
                        self.lastTaskSummary = String(localized: "\(finishedKind.displayName) 完成")
                        self.appendTaskLog(String(localized: "✓ 任务完成（退出码 0）"))
                    } else {
                        self.lastTaskSummary = String(localized: "\(finishedKind.displayName) 结束（退出码 \(code)）")
                        self.appendTaskLog(String(localized: "✕ 任务退出（退出码 \(code)）"))
                    }
                    onDone?(code)
                }
            }
        )

        let started = pipelineRunner.run(
            kind: kind,
            bookId: bookId,
            subcommandArgs: args,
            config: config,
            callbacks: callbacks
        )
        if !started {
            flushPendingTaskLogs()
            isRunningTask = false
            taskProgress = nil
            onDone?(-1)
        }
        return started
    }

    private func enqueueTaskLog(_ line: String) {
        pendingLogLines.append(line)
        guard logFlushTask == nil else { return }
        logFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            self?.flushPendingTaskLogs()
        }
    }

    private func flushPendingTaskLogs() {
        logFlushTask?.cancel()
        logFlushTask = nil
        guard !pendingLogLines.isEmpty else { return }
        let batch = pendingLogLines
        pendingLogLines.removeAll(keepingCapacity: true)
        for line in batch {
            nextLogId &+= 1
            taskLogs.append(TaskLogLine(id: nextLogId, text: line))
        }
        if taskLogs.count > 1000 {
            taskLogs.removeFirst(taskLogs.count - 1000)
        }
    }

    private func appendTaskLog(_ line: String) {
        nextLogId &+= 1
        taskLogs.append(TaskLogLine(id: nextLogId, text: line))
        if taskLogs.count > 1000 {
            taskLogs.removeFirst(taskLogs.count - 1000)
        }
    }

    private func scheduleConfigPersistAndCheck(old: PipelineConfig) {
        let new = config
        configSaveTask?.cancel()
        configSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            ConfigStorage.save(self.config)
        }
        if old.pipelineDir != new.pipelineDir || old.uvPath != new.uvPath {
            updateEnvironmentStatus()
        }
    }

    private func bindServerCallbacks() {
        httpServer.onStateChange = { [weak self] state in
            Task { @MainActor in
                self?.serverState = state
            }
        }
        httpServer.onRequestLog = { [weak self] entry in
            Task { @MainActor in
                guard let self else { return }
                self.requestLogs.insert(entry, at: 0)
                if self.requestLogs.count > 200 {
                    self.requestLogs.removeLast(self.requestLogs.count - 200)
                }
            }
        }
    }

    private func startNetworkMonitoring() {
        networkResolver.startMonitoring { [weak self] addresses in
            Task { @MainActor in
                self?.lanAddresses = addresses
            }
        }
    }

    private static func parsePortArgument() -> Int? {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--port"), idx + 1 < args.count, let port = Int(args[idx + 1]) {
            return port
        }
        return nil
    }
}
