import Foundation
import JavaScriptCore
import SwiftUI
import UIKit

struct PinyinToken: Equatable, Hashable, Sendable {
    let origin: String
    let pinyin: String
    let isChinese: Bool
}

enum PinyinFont {
    static let familyName = "Andika"

    static func uiFont(size: CGFloat) -> UIFont {
        UIFont(name: familyName, size: size) ?? UIFont.systemFont(ofSize: size, weight: .regular)
    }

    static func swiftUIFont(size: CGFloat) -> Font {
        Font.custom(familyName, size: size)
    }
}

private final class PinyinTokenArrayBox: NSObject {
    let tokens: [PinyinToken]
    init(_ tokens: [PinyinToken]) {
        self.tokens = tokens
    }
}

private final class StringArrayBox: NSObject {
    let values: [String]
    init(_ values: [String]) {
        self.values = values
    }
}

/// 基于 `pinyin-pro` 的离线注音引擎：
/// - 严格按小学课本标注「一 / 不」本调并从 `polyphone_dict.json` 加载高频多音字词典；
/// - 非等长口语转写通过 `PinyinAlignmentMatcher` 锚点对齐，且按 Grapheme Cluster 对齐；
/// - 预热可取消，且提供非阻塞缓存读 + 异步注音接口消除主线程阻塞。
final class PinyinService: @unchecked Sendable {
    static let shared = PinyinService()

    private let queue = DispatchQueue(label: "com.gdy.yuting.pinyin", qos: .userInitiated)
    private let sentenceCache = NSCache<NSString, PinyinTokenArrayBox>()
    private let polyphonicCache = NSCache<NSString, StringArrayBox>()
    private let preheatLock = NSLock()
    private var preheatGeneration: UInt64 = 0

    private var jsContext: JSContext?
    private var annotateFn: JSValue?
    private var multipleFn: JSValue?
    private var isPinyinProLoaded = false

    private init() {
        sentenceCache.countLimit = 6000
        polyphonicCache.countLimit = 4000
    }

    /// 仅查内存缓存（零阻塞，用于主线程快速布局/绘制；命中返回 tokens，未命中返回 nil）。
    func cachedAnnotate(text: String, spokenText: String? = nil) -> [PinyinToken]? {
        guard !text.isEmpty else { return [] }
        let cacheKey = Self.cacheKey(text: text, spokenText: spokenText)
        return sentenceCache.object(forKey: cacheKey)?.tokens
    }

    func annotate(sentence: SentenceItem) -> [PinyinToken] {
        annotate(text: sentence.displayText, spokenText: sentence.spokenText)
    }

    func annotate(text: String, spokenText: String? = nil) -> [PinyinToken] {
        guard !text.isEmpty else { return [] }
        let cacheKey = Self.cacheKey(text: text, spokenText: spokenText)
        if let cached = sentenceCache.object(forKey: cacheKey) {
            return cached.tokens
        }

        return queue.sync {
            if let cached = sentenceCache.object(forKey: cacheKey) {
                return cached.tokens
            }
            return computeAndCacheLocked(text: text, spokenText: spokenText, cacheKey: cacheKey)
        }
    }

    /// 异步批量注音：在 `.userInitiated` 后台并行完成计算，彻底消除主线程 `queue.sync` 阻塞与优先级反转。
    func annotateAsync(items: [(text: String, spokenText: String?)]) async -> [[PinyinToken]] {
        guard !items.isEmpty else { return [] }
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: items.map { _ in [] })
                    return
                }
                let out = items.map { item -> [PinyinToken] in
                    guard !item.text.isEmpty else { return [] }
                    let key = Self.cacheKey(text: item.text, spokenText: item.spokenText)
                    if let hit = self.sentenceCache.object(forKey: key) {
                        return hit.tokens
                    }
                    return self.computeAndCacheLocked(text: item.text, spokenText: item.spokenText, cacheKey: key)
                }
                continuation.resume(returning: out)
            }
        }
    }

    func allPinyins(for character: String) -> [String] {
        let trimmed = character.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return [] }
        let single = String(first)
        let key = single as NSString
        if let cached = polyphonicCache.object(forKey: key) {
            return cached.values
        }
        return queue.sync {
            if let cached = polyphonicCache.object(forKey: key) {
                return cached.values
            }
            ensureInitializedLocked()
            return runAllPinyinsLocked(for: single)
        }
    }

    /// 可取消异步预热整章拼音缓存：快速切章时自动中止旧章预热，防止后台任务占锁阻塞主线程。
    func preheat(alignment: ChapterAlignment) {
        preheatLock.lock()
        preheatGeneration &+= 1
        let gen = preheatGeneration
        preheatLock.unlock()

        let title = alignment.title
        let sentences = alignment.flattenedSentences()
        queue.async { [weak self] in
            guard let self else { return }
            guard self.isCurrentPreheat(gen) else { return }
            _ = self.computeIfUncachedLocked(text: title, spokenText: nil)
            for s in sentences {
                guard self.isCurrentPreheat(gen) else { return }
                _ = self.computeIfUncachedLocked(text: s.displayText, spokenText: s.spokenText)
            }
        }
    }

    private func isCurrentPreheat(_ gen: UInt64) -> Bool {
        preheatLock.lock()
        defer { preheatLock.unlock() }
        return preheatGeneration == gen
    }

    private func computeIfUncachedLocked(text: String, spokenText: String?) -> [PinyinToken] {
        guard !text.isEmpty else { return [] }
        let key = Self.cacheKey(text: text, spokenText: spokenText)
        if let hit = sentenceCache.object(forKey: key) {
            return hit.tokens
        }
        return computeAndCacheLocked(text: text, spokenText: spokenText, cacheKey: key)
    }

    private func computeAndCacheLocked(text: String, spokenText: String?, cacheKey: NSString) -> [PinyinToken] {
        ensureInitializedLocked()
        var result = runAnnotateLocked(text)

        if let spokenText, !spokenText.isEmpty, spokenText != text, !result.isEmpty {
            let displayChars = Array(text)
            let spokenChars = Array(spokenText)
            if result.count == displayChars.count {
                let spokenTokens = runAnnotateLocked(spokenText)
                if spokenTokens.count == spokenChars.count {
                    let aligned = PinyinAlignmentMatcher.alignSpokenToDisplay(
                        displayChars: displayChars,
                        spokenChars: spokenChars,
                        spokenPinyins: spokenTokens.map(\.pinyin),
                        baseDisplayPinyins: result.map(\.pinyin),
                        allPinyinsForChar: { ch in
                            self.runAllPinyinsLocked(for: String(ch))
                        }
                    )
                    for idx in 0..<result.count where result[idx].isChinese && !aligned[idx].isEmpty {
                        result[idx] = PinyinToken(origin: result[idx].origin, pinyin: aligned[idx], isChinese: true)
                    }
                }
            }
        }

        // 仅当引擎正常加载完成时才写入持久化内存缓存，防止失败回退结果永久污染缓存
        if isPinyinProLoaded {
            sentenceCache.setObject(PinyinTokenArrayBox(result), forKey: cacheKey)
        }
        return result
    }

    private static func cacheKey(text: String, spokenText: String?) -> NSString {
        "\(text)\u{001F}\(spokenText ?? "")" as NSString
    }

    private func ensureInitializedLocked() {
        guard jsContext == nil else { return }
        guard let ctx = JSContext() else { return }
        ctx.evaluateScript("var globalThis = this; var self = this;")

        if let url = Bundle.main.url(forResource: "pinyin-pro.min", withExtension: "js"),
           let script = try? String(contentsOf: url, encoding: .utf8) {
            ctx.evaluateScript(script)
            isPinyinProLoaded = ctx.evaluateScript("typeof pinyinPro !== 'undefined'")?.toBool() ?? false
        }

        if let dictURL = Bundle.main.url(forResource: "polyphone_dict", withExtension: "json"),
           let dictData = try? Data(contentsOf: dictURL),
           let dictJSON = String(data: dictData, encoding: .utf8) {
            ctx.evaluateScript("""
            if (typeof pinyinPro !== 'undefined' && pinyinPro.customPinyin) {
                pinyinPro.customPinyin(\(dictJSON));
            }
            """)
        }

        ctx.evaluateScript("""
        function __yutingAnnotate(text) {
            if (typeof pinyinPro === 'undefined') return [];
            var res = pinyinPro.pinyin(text, { type: 'all', toneType: 'symbol', toneSandhi: false });
            var out = [];
            for (var i = 0; i < res.length; i++) {
                var item = res[i];
                var origin = item.origin || '';
                if (!origin) continue;
                var py = item.isZh ? (item.pinyin || '') : '';
                var zh = !!item.isZh;
                // 若遇到 UTF-16 代理对拆分成两项且无后续字符，保持与 Swift Grapheme 对齐合并
                if (i + 1 < res.length && origin.length === 1) {
                    var c = origin.charCodeAt(0);
                    var nc = (res[i + 1].origin || '').charCodeAt(0);
                    if (c >= 0xD800 && c <= 0xDBFF && nc >= 0xDC00 && nc <= 0xDFFF) {
                        origin = origin + res[i + 1].origin;
                        py = py || (res[i + 1].isZh ? (res[i + 1].pinyin || '') : '');
                        zh = zh || !!res[i + 1].isZh;
                        i++;
                    }
                }
                out.push({ origin: origin, pinyin: py, isZh: zh });
            }
            return out;
        }
        function __yutingMultiple(ch) {
            if (typeof pinyinPro === 'undefined') return [];
            var arr = pinyinPro.pinyin(ch, { multiple: true, type: 'array', toneType: 'symbol' });
            return Array.isArray(arr) ? arr : [];
        }
        """)

        self.jsContext = ctx
        self.annotateFn = ctx.objectForKeyedSubscript("__yutingAnnotate")
        self.multipleFn = ctx.objectForKeyedSubscript("__yutingMultiple")
    }

    private func runAnnotateLocked(_ text: String) -> [PinyinToken] {
        guard isPinyinProLoaded,
              let annotateFn,
              let rawArray = annotateFn.call(withArguments: [text])?.toArray() else {
            return text.map { ch in
                PinyinToken(origin: String(ch), pinyin: "", isChinese: Self.isChineseChar(ch))
            }
        }
        var tokens: [PinyinToken] = []
        tokens.reserveCapacity(rawArray.count)
        for item in rawArray {
            if let dict = item as? [String: Any] {
                let origin = dict["origin"] as? String ?? ""
                let pinyin = dict["pinyin"] as? String ?? ""
                let isZh = dict["isZh"] as? Bool ?? false
                tokens.append(PinyinToken(origin: origin, pinyin: pinyin, isChinese: isZh))
            }
        }
        // 严格保证输出 token 数量与 Swift Array(text) 一一对应，彻底杜绝 Grapheme 与 UTF-16 偏移错位
        if tokens.count != text.count {
            return text.map { ch in
                let s = String(ch)
                if let matched = tokens.first(where: { $0.origin == s }) {
                    return matched
                }
                return PinyinToken(origin: s, pinyin: "", isChinese: Self.isChineseChar(ch))
            }
        }
        return tokens
    }

    private func runAllPinyinsLocked(for single: String) -> [String] {
        let key = single as NSString
        if let cached = polyphonicCache.object(forKey: key) {
            return cached.values
        }
        var unique: [String] = []
        if isPinyinProLoaded, let raw = multipleFn?.call(withArguments: [single])?.toArray() as? [String] {
            for py in raw where !py.isEmpty && !unique.contains(py) {
                unique.append(py)
            }
        }
        if isPinyinProLoaded {
            polyphonicCache.setObject(StringArrayBox(unique), forKey: key)
        }
        return unique
    }

    static func isChineseChar(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0x20000...0x2A6DF).contains(v) {
                return true
            }
        }
        return false
    }
}
