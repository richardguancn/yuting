import Foundation
import SwiftUI

enum ReaderTheme: String, CaseIterable, Codable, Identifiable {
    case system
    case paper
    case parchment
    case night

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return String(localized: "自动")
        case .paper: return String(localized: "纸白")
        case .parchment: return String(localized: "护眼")
        case .night: return String(localized: "深夜")
        }
    }

    func resolved(for systemScheme: ColorScheme) -> ReaderTheme {
        switch self {
        case .system:
            return systemScheme == .dark ? .night : .paper
        case .paper, .parchment, .night:
            return self
        }
    }

    var backgroundColor: Color {
        switch self {
        case .system, .paper: return Color(red: 0.99, green: 0.985, blue: 0.97)
        case .parchment: return Color(red: 0.955, green: 0.935, blue: 0.875)
        case .night: return Color(red: 0.085, green: 0.09, blue: 0.105)
        }
    }

    var surfaceColor: Color {
        switch self {
        case .system, .paper: return Color.white
        case .parchment: return Color(red: 0.975, green: 0.96, blue: 0.915)
        case .night: return Color(red: 0.14, green: 0.145, blue: 0.165)
        }
    }

    var textColor: Color {
        switch self {
        case .system, .paper: return Color(red: 0.13, green: 0.125, blue: 0.12)
        case .parchment: return Color(red: 0.21, green: 0.18, blue: 0.14)
        case .night: return Color(red: 0.90, green: 0.90, blue: 0.92)
        }
    }

    var secondaryTextColor: Color {
        switch self {
        case .system, .paper: return Color(red: 0.45, green: 0.44, blue: 0.42)
        case .parchment: return Color(red: 0.48, green: 0.43, blue: 0.36)
        case .night: return Color(red: 0.58, green: 0.59, blue: 0.63)
        }
    }

    var highlightBackground: Color {
        switch self {
        case .system, .paper: return Color(red: 1.0, green: 0.91, blue: 0.78)
        case .parchment: return Color(red: 0.98, green: 0.86, blue: 0.66)
        case .night: return Color(red: 0.44, green: 0.27, blue: 0.14)
        }
    }

    var dividerColor: Color {
        switch self {
        case .system, .paper: return Color.black.opacity(0.07)
        case .parchment: return Color(red: 0.45, green: 0.35, blue: 0.20).opacity(0.12)
        case .night: return Color.white.opacity(0.10)
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .night: return .dark
        case .paper, .parchment: return .light
        }
    }
}

struct BookProgress: Codable, Equatable {
    var bookId: String
    var chapterId: String
    var positionMs: Int
    var updatedAt: Date
}

struct BookReadingPosition: Codable, Hashable {
    let chapterId: String
    var itemId: String? = nil
}

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en
    case ja
    case ko
    case es
    case fr
    case de
    case ptBR = "pt-BR"
    case it

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return String(localized: "跟随系统")
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .es: return "Español"
        case .fr: return "Français"
        case .de: return "Deutsch"
        case .ptBR: return "Português (Brasil)"
        case .it: return "Italiano"
        }
    }

    var resolvedLocale: Locale {
        switch self {
        case .system: return .autoupdatingCurrent
        default: return Locale(identifier: rawValue)
        }
    }

    var isChinese: Bool {
        self == .zhHans || self == .zhHant
    }

    static let defaultsKey = "yuting.appLanguage"

    static var saved: AppLanguage {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(AppLanguage.init) ?? .system
    }

    static func apply(_ language: AppLanguage) {
        UserDefaults.standard.set(language.rawValue, forKey: defaultsKey)
        if language == .system {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([language.rawValue], forKey: "AppleLanguages")
        }
    }
}

@MainActor
final class ReadingSettingsStore: ObservableObject {
    @Published var theme: ReaderTheme {
        didSet { UserDefaults.standard.set(theme.rawValue, forKey: Keys.theme) }
    }
    @Published var fontSize: Double {
        didSet { UserDefaults.standard.set(fontSize, forKey: Keys.fontSize) }
    }
    @Published var lineSpacing: Double {
        didSet { UserDefaults.standard.set(lineSpacing, forKey: Keys.lineSpacing) }
    }
    @Published var playbackRate: Float {
        didSet { UserDefaults.standard.set(playbackRate, forKey: Keys.playbackRate) }
    }
    @Published var serverURLString: String {
        didSet { UserDefaults.standard.set(serverURLString, forKey: Keys.serverURL) }
    }
    @Published var lockScreenLyricsEnabled: Bool {
        didSet { UserDefaults.standard.set(lockScreenLyricsEnabled, forKey: Keys.lockScreenLyricsEnabled) }
    }
    static var supportsChineseLearningFeatures: Bool {
        let saved = AppLanguage.saved
        if saved != .system {
            return saved.isChinese
        }
        let lang = Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "zh-Hans"
        return lang.lowercased().hasPrefix("zh")
    }

    @Published var appLanguage: AppLanguage {
        didSet {
            guard appLanguage != oldValue else { return }
            AppLanguage.apply(appLanguage)
            needsLanguageRestart = true
            if !Self.supportsChineseLearningFeatures {
                isChildModeEnabled = false
                showPinyin = false
            } else {
                isChildModeEnabled = UserDefaults.standard.object(forKey: Keys.isChildModeEnabled) as? Bool ?? false
                showPinyin = UserDefaults.standard.object(forKey: Keys.showPinyin) as? Bool ?? false
            }
        }
    }
    @Published private(set) var needsLanguageRestart = false

    @Published var isChildModeEnabled: Bool {
        didSet {
            if Self.supportsChineseLearningFeatures {
                UserDefaults.standard.set(isChildModeEnabled, forKey: Keys.isChildModeEnabled)
            }
        }
    }
    @Published var showPinyin: Bool {
        didSet {
            if Self.supportsChineseLearningFeatures {
                UserDefaults.standard.set(showPinyin, forKey: Keys.showPinyin)
            }
        }
    }
    @Published var childFontSize: Double {
        didSet { UserDefaults.standard.set(childFontSize, forKey: Keys.childFontSize) }
    }
    @Published var childPlaybackRate: Float {
        didSet { UserDefaults.standard.set(childPlaybackRate, forKey: Keys.childPlaybackRate) }
    }
    @Published private(set) var progressByBook: [String: BookProgress] = [:]
    @Published private(set) var lastBookId: String?

    private enum Keys {
        static let theme = "yuting.theme"
        static let fontSize = "yuting.fontSize"
        static let lineSpacing = "yuting.lineSpacing"
        static let playbackRate = "yuting.playbackRate"
        static let serverURL = "yuting.serverURL"
        static let lockScreenLyricsEnabled = "yuting.lockScreenLyricsEnabled"
        static let isChildModeEnabled = "yuting.isChildModeEnabled"
        static let showPinyin = "yuting.showPinyin"
        static let childFontSize = "yuting.childFontSize"
        static let childPlaybackRate = "yuting.childPlaybackRate"
        static let autoEnabledPinyinInChildMode = "yuting.autoEnabledPinyinInChildMode"
        static let savedAdultPlaybackRate = "yuting.savedAdultPlaybackRate"
        static let progressMap = "yuting.progressMap"
        static let lastBookId = "yuting.lastBookId"
        static let readingPositions = "yuting.readingPositions"
    }

    private var cachedProgressMap: [String: BookProgress] = [:]
    private var readingPositions: [String: BookReadingPosition] = [:]
    private let persistenceQueue = DispatchQueue(label: "com.gdy.yuting.progressStore", qos: .utility)
    private let encoder = JSONEncoder()
    private var pendingProgressSave: DispatchWorkItem?
    private var pendingPositionSave: DispatchWorkItem?

    init() {
        let savedTheme = UserDefaults.standard.string(forKey: Keys.theme).flatMap(ReaderTheme.init) ?? .system
        self.theme = savedTheme
        let fs = UserDefaults.standard.double(forKey: Keys.fontSize)
        self.fontSize = fs > 0 ? fs : 19.0
        let ls = UserDefaults.standard.double(forKey: Keys.lineSpacing)
        self.lineSpacing = ls > 0 ? ls : 11.0
        let rate = UserDefaults.standard.float(forKey: Keys.playbackRate)
        self.playbackRate = rate > 0 ? rate : 1.0
        self.serverURLString = UserDefaults.standard.string(forKey: Keys.serverURL) ?? ""
        self.lockScreenLyricsEnabled = UserDefaults.standard.object(forKey: Keys.lockScreenLyricsEnabled) as? Bool ?? true
        self.appLanguage = AppLanguage.saved
        self.isChildModeEnabled = Self.supportsChineseLearningFeatures
            ? (UserDefaults.standard.object(forKey: Keys.isChildModeEnabled) as? Bool ?? false)
            : false
        self.showPinyin = Self.supportsChineseLearningFeatures
            ? (UserDefaults.standard.object(forKey: Keys.showPinyin) as? Bool ?? false)
            : false
        let cfs = UserDefaults.standard.double(forKey: Keys.childFontSize)
        self.childFontSize = cfs > 0 ? cfs : 28.0
        let crate = UserDefaults.standard.float(forKey: Keys.childPlaybackRate)
        self.childPlaybackRate = crate > 0 ? crate : 0.85
        self.lastBookId = UserDefaults.standard.string(forKey: Keys.lastBookId)

        if let raw = UserDefaults.standard.data(forKey: Keys.progressMap),
           let decoded = try? JSONDecoder().decode([String: BookProgress].self, from: raw) {
            self.cachedProgressMap = decoded
            self.progressByBook = decoded
        }
        if let raw = UserDefaults.standard.data(forKey: Keys.readingPositions),
           let positions = try? JSONDecoder().decode([String: BookReadingPosition].self, from: raw) {
            readingPositions = positions
        }
    }

    func enterChildMode(player: AudioPlayerManager) {
        guard Self.supportsChineseLearningFeatures, !isChildModeEnabled else { return }
        UserDefaults.standard.set(playbackRate, forKey: Keys.savedAdultPlaybackRate)
        if !showPinyin {
            showPinyin = true
            UserDefaults.standard.set(true, forKey: Keys.autoEnabledPinyinInChildMode)
        } else {
            UserDefaults.standard.set(false, forKey: Keys.autoEnabledPinyinInChildMode)
        }
        isChildModeEnabled = true
        player.playbackRate = childPlaybackRate
    }

    func exitChildMode(player: AudioPlayerManager) {
        guard isChildModeEnabled else { return }
        isChildModeEnabled = false
        if UserDefaults.standard.bool(forKey: Keys.autoEnabledPinyinInChildMode) {
            showPinyin = false
        }
        UserDefaults.standard.set(false, forKey: Keys.autoEnabledPinyinInChildMode)
        let savedAdult = UserDefaults.standard.float(forKey: Keys.savedAdultPlaybackRate)
        player.playbackRate = savedAdult > 0 ? savedAdult : 1.0
    }

    func syncPlaybackRate(_ rate: Float) {
        if isChildModeEnabled {
            childPlaybackRate = rate
        } else {
            playbackRate = rate
        }
    }

    func progress(for bookId: String) -> BookProgress? {
        cachedProgressMap[bookId]
    }

    func readingPosition(for bookId: String) -> BookReadingPosition? {
        readingPositions[bookId]
    }

    func saveReadingPosition(_ position: BookReadingPosition, for bookId: String) {
        guard readingPositions[bookId] != position else { return }
        readingPositions[bookId] = position
        let snapshot = readingPositions
        pendingPositionSave?.cancel()
        let work = DispatchWorkItem { [encoder] in
            if let data = try? encoder.encode(snapshot) {
                UserDefaults.standard.set(data, forKey: Keys.readingPositions)
            }
        }
        pendingPositionSave = work
        persistenceQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func saveProgress(bookId: String, chapterId: String, positionMs: Int, notifyUI: Bool = true) {
        let record = BookProgress(
            bookId: bookId,
            chapterId: chapterId,
            positionMs: max(0, positionMs),
            updatedAt: Date()
        )
        cachedProgressMap[bookId] = record
        let snapshot = cachedProgressMap
        pendingProgressSave?.cancel()
        let work = DispatchWorkItem { [encoder] in
            UserDefaults.standard.set(bookId, forKey: Keys.lastBookId)
            if let data = try? encoder.encode(snapshot) {
                UserDefaults.standard.set(data, forKey: Keys.progressMap)
            }
        }
        pendingProgressSave = work
        if notifyUI {
            persistenceQueue.async(execute: work)
            progressByBook = cachedProgressMap
            lastBookId = bookId
        } else {
            persistenceQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
    }
}
