import AppKit
import Foundation
import ServiceManagement

@MainActor
final class AppStore: ObservableObject {
    @Published var config: PipelineConfig {
        didSet {
            ConfigStorage.save(config)
            updateEnvironmentStatus()
        }
    }

    @Published private(set) var serverState: LocalHTTPServer.State = .stopped
    @Published private(set) var lanAddresses: [NetworkInterfaceAddress] = []
    @Published private(set) var books: [LocalBookSummary] = []
    @Published private(set) var requestLogs: [RequestLogEntry] = []
    @Published private(set) var environmentStatus: EnvironmentStatus
    @Published private(set) var cachedModels: [String] = []

    @Published private(set) var isRunningTask: Bool = false
    @Published private(set) var taskProgress: PipelineProgress?
    @Published private(set) var taskLogs: [String] = []
    @Published private(set) var lastTaskSummary: String?
    @Published private(set) var liveSynthesis: LiveSynthesisSession?

    @Published var launchAtLoginEnabled: Bool = false
    @Published var launchAtLoginMessage: String?

    private let httpServer: LocalHTTPServer
    private let networkResolver = NetworkAddressResolver()
    private let pipelineRunner = PipelineRunner()
    private var overridePortForSession: Int?

    private struct SavedSynthesis: Codable {
        let id: UUID
        let chapterIds: [String]
        let options: [String]
    }

    init() {
        let initialConfig = ConfigStorage.load()
        self.config = initialConfig
        self.environmentStatus = PipelineRunner.checkEnvironment(config: initialConfig)
        self.httpServer = LocalHTTPServer(audiobooksDir: URL(fileURLWithPath: initialConfig.audiobooksDir))
        self.cachedModels = PipelineConfig.discoverCachedHuggingFaceModels()
        self.overridePortForSession = Self.parsePortArgument()

        refreshLaunchAtLoginState()
        bindServerCallbacks()
        startNetworkMonitoring()
        reloadBooks()

        if initialConfig.autoStartServer {
            startServer()
        }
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

    func startServer() {
        httpServer.updateAudiobooksDir(URL(fileURLWithPath: config.audiobooksDir))
        httpServer.start(port: effectivePort)
    }

    func stopServer() {
        httpServer.stop()
    }

    func restartServer() {
        overridePortForSession = nil
        httpServer.updateAudiobooksDir(URL(fileURLWithPath: config.audiobooksDir))
        httpServer.start(port: config.port)
        reloadBooks()
    }

    func shutdown() {
        pipelineRunner.cancel()
        httpServer.stop()
        networkResolver.stopMonitoring()
    }

    func reloadBooks() {
        let dirURL = URL(fileURLWithPath: config.audiobooksDir)
        books = BookScanner.scanForUI(audiobooksDir: dirURL)
    }

    func refreshCachedModels() {
        cachedModels = PipelineConfig.discoverCachedHuggingFaceModels()
    }

    func updateEnvironmentStatus() {
        environmentStatus = PipelineRunner.checkEnvironment(config: config)
    }

    func clearRequestLogs() {
        requestLogs.removeAll()
    }

    func clearTaskLogs() {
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
            launchAtLoginMessage = "无法更新开机自启设置：\(error.localizedDescription)（若从临时构建目录运行，请先安装至“应用程序”目录）"
        }
    }

    func refreshLaunchAtLoginState() {
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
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
        guard cleanId.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil else {
            appendTaskLog("书目目录 ID 只允许使用字母、数字、下划线和连字符。")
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
            self.reloadBooks()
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
            self?.reloadBooks()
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
            self?.reloadBooks()
            onDone?(code == 0)
        }
    }

    func loadIntroScripts(for book: LocalBookSummary) -> (author: IntroScriptDoc, overview: IntroScriptDoc) {
        let scriptsDir = book.bookDirURL.appendingPathComponent("scripts", isDirectory: true)
        let authorURL = scriptsDir.appendingPathComponent("author_intro.json")
        let overviewURL = scriptsDir.appendingPathComponent("book_overview.json")

        let decoder = JSONDecoder()
        let authorDoc: IntroScriptDoc = {
            if let data = try? Data(contentsOf: authorURL),
               let doc = try? decoder.decode(IntroScriptDoc.self, from: data) {
                return doc
            }
            return IntroScriptDoc(
                title: "作者简介：\(book.dto.author)",
                authorGender: book.dto.authorGender,
                refLang: "",
                sources: [],
                paragraphs: [
                    IntroParagraphDraft(kind: "heading", text: "导读一 作者简介与写作背景：\(book.dto.author)"),
                    IntroParagraphDraft(kind: "body", text: "在正式进入《\(book.dto.title)》之前，我们先认识本书的作者\(book.dto.author)及本书的写作背景。"),
                ]
            )
        }()

        let overviewDoc: IntroScriptDoc = {
            if let data = try? Data(contentsOf: overviewURL),
               let doc = try? decoder.decode(IntroScriptDoc.self, from: data) {
                return doc
            }
            return IntroScriptDoc(
                title: "全书概览：《\(book.dto.title)》",
                authorGender: nil,
                refLang: nil,
                sources: nil,
                paragraphs: [
                    IntroParagraphDraft(kind: "heading", text: "导读二 全书概览：《\(book.dto.title)》"),
                    IntroParagraphDraft(kind: "body", text: "《\(book.dto.title)》由\(book.dto.author)所著，本节为您梳理全书核心主线与各章节结构。"),
                ]
            )
        }()

        return (authorDoc, overviewDoc)
    }

    func saveIntroScripts(
        for book: LocalBookSummary,
        author: IntroScriptDoc,
        overview: IntroScriptDoc,
        onDone: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        let scriptsDir = book.bookDirURL.appendingPathComponent("scripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]

        var cleanAuthor = author
        cleanAuthor.paragraphs = author.paragraphs.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        var cleanOverview = overview
        cleanOverview.paragraphs = overview.paragraphs.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        if let data = try? encoder.encode(cleanAuthor) {
            try? data.write(to: scriptsDir.appendingPathComponent("author_intro.json"), options: .atomic)
        }
        if let data = try? encoder.encode(cleanOverview) {
            try? data.write(to: scriptsDir.appendingPathComponent("book_overview.json"), options: .atomic)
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

        let requested = chapterIds.isEmpty ? book.dto.chapters.map(\.id) : chapterIds
        var options = [
            "--mode", voiceMode.rawValue,
            "--progress-every", "1",
            "--batch-size", "\(max(1, config.batchSize))",
        ]
        if missingOnly {
            options.append("--missing-only")
        }
        let speaker = (speakerOverride ?? config.defaultSpeaker).trimmingCharacters(in: .whitespaces)
        if !speaker.isEmpty {
            options += ["--speaker", speaker]
        }
        if voiceMode == .authorPreferred, let ref = refAudioOverride?.trimmingCharacters(in: .whitespaces), !ref.isEmpty {
            options += ["--ref-audio", ref]
        }
        options += commonModelArgs(targetLanguage: "chinese")
        return startSynthesis(SavedSynthesis(id: UUID(), chapterIds: requested, options: options), book: book)
    }

    func canResumeSynthesis(for book: LocalBookSummary) -> Bool {
        guard let task = savedSynthesis(for: book) else { return false }
        return !Set(task.chapterIds).isDisjoint(with: book.dto.chapters.map(\.id))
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
        } catch {
            appendTaskLog("无法保存合成任务：\(error.localizedDescription)")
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
            self?.reloadBooks()
        }
        guard started else { return nil }
        liveSynthesis = session
        return session
    }

    func findPublicAuthorVoice(for book: LocalBookSummary) {
        launchPipelineTask(
            kind: .findAuthorVoice,
            bookId: book.id,
            args: ["find-author-voice", "--book-dir", book.bookDirURL.path]
        ) { [weak self] _ in
            self?.reloadBooks()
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
        let speaker = (speakerOverride ?? config.defaultSpeaker).trimmingCharacters(in: .whitespaces)
        if !speaker.isEmpty {
            args += ["--speaker", speaker]
        }
        if voiceMode == .authorPreferred, let ref = refAudioOverride?.trimmingCharacters(in: .whitespaces), !ref.isEmpty {
            args += ["--ref-audio", ref]
        }
        args += commonModelArgs(targetLanguage: config.targetLanguage)

        launchPipelineTask(kind: .sampleVoices, bookId: book.dto.bookId, args: args) { [weak self] exitCode in
            if exitCode == 0 {
                let sampleDir = book.bookDirURL.appendingPathComponent("voice_samples")
                if FileManager.default.fileExists(atPath: sampleDir.path) {
                    NSWorkspace.shared.open(sampleDir)
                }
            }
            self?.reloadBooks()
        }
    }

    func verifyBook(_ book: LocalBookSummary) {
        let args = [
            "verify",
            "--book-dir", book.bookDirURL.path,
            "--no-audio",
        ]
        launchPipelineTask(kind: .verify, bookId: book.dto.bookId, args: args) { [weak self] _ in
            self?.reloadBooks()
        }
    }

    func cancelCurrentTask() {
        pipelineRunner.cancel()
        appendTaskLog("[提示] 已请求终止当前任务...")
    }

    // MARK: - 内部辅助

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
            appendTaskLog("[提示] 已有任务正在执行，请等待完成或先停止当前任务。")
            return false
        }

        isRunningTask = true
        lastTaskSummary = nil
        taskProgress = PipelineProgress(
            taskKind: kind,
            bookId: bookId,
            chapterId: "",
            current: 0,
            total: 0,
            previewText: "正在初始化..."
        )

        let callbacks = PipelineRunner.Callbacks(
            onLog: { [weak self] line in
                Task { @MainActor in
                    self?.appendTaskLog(line)
                }
            },
            onProgress: { [weak self] prog in
                Task { @MainActor in
                    self?.taskProgress = prog
                }
            },
            onLibraryChanged: { [weak self] in
                Task { @MainActor in
                    self?.reloadBooks()
                }
            },
            onFinished: { [weak self] code, cancelled, finishedKind in
                Task { @MainActor in
                    guard let self else { return }
                    self.isRunningTask = false
                    self.taskProgress = nil
                    if cancelled {
                        self.lastTaskSummary = "\(finishedKind.rawValue) 已停止"
                        self.appendTaskLog("■ 已手动停止任务")
                    } else if code == 0 {
                        self.lastTaskSummary = "\(finishedKind.rawValue) 完成"
                        self.appendTaskLog("✓ 任务完成（退出码 0）")
                    } else {
                        self.lastTaskSummary = "\(finishedKind.rawValue) 结束（退出码 \(code)）"
                        self.appendTaskLog("✕ 任务退出（退出码 \(code)）")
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
            isRunningTask = false
            taskProgress = nil
        }
        return started
    }

    private func appendTaskLog(_ line: String) {
        taskLogs.append(line)
        if taskLogs.count > 1000 {
            taskLogs.removeFirst(taskLogs.count - 1000)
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
