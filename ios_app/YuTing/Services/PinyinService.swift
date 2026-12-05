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

/// 基于 JinZi 同款 `pinyin-pro` 的离线注音引擎，严格按小学课本标注「一 / 不」本调并支持多音字校对。
final class PinyinService: @unchecked Sendable {
    static let shared = PinyinService()

    private let queue = DispatchQueue(label: "com.gdy.yuting.pinyin", qos: .userInitiated)
    private let sentenceCache = NSCache<NSString, PinyinTokenArrayBox>()
    private let polyphonicCache = NSCache<NSString, StringArrayBox>()

    private var jsContext: JSContext?
    private var annotateFn: JSValue?
    private var multipleFn: JSValue?

    /// 对齐后端 `audiobook_pipeline/src/audiobook/polyphone.py` 的高频多音字词典（严格保持“一/不”本调）。
    private static let customPolyphoneDict: [String: String] = [
        "死心塌地": "sǐ xīn tā dì",
        "幕天席地": "mù tiān xí dì",
        "脚踏实地": "jiǎo tà shí dì",
        "长不大": "zhǎng bù dà",
        "长不高": "zhǎng bù gāo",
        "长成": "zhǎng chéng",
        "长高": "zhǎng gāo",
        "长大": "zhǎng dà",
        "成长": "chéng zhǎng",
        "家长": "jiā zhǎng",
        "长辈": "zhǎng bèi",
        "年长": "nián zhǎng",
        "助长": "zhù zhǎng",
        "生长": "shēng zhǎng",
        "长子": "zhǎng zǐ",
        "长女": "zhǎng nǚ",
        "长孙": "zhǎng sūn",
        "痴长": "chī zhǎng",
        "见长": "jiàn zhǎng",
        "创伤": "chuāng shāng",
        "重创": "zhòng chuāng",
        "创口": "chuāng kǒu",
        "创痛": "chuāng tòng",
        "角色": "jué sè",
        "主角": "zhǔ jué",
        "配角": "pèi jué",
        "角逐": "jué zhú",
        "强迫": "qiǎng pò",
        "勉强": "miǎn qiǎng",
        "牵强": "qiān qiǎng",
        "强求": "qiǎng qiú",
        "强颜": "qiǎng yán",
        "倔强": "jué jiàng",
        "为人处世": "wéi rén chǔ shì",
        "为人父母": "wéi rén fù mǔ",
        "为人父": "wéi rén fù",
        "为人母": "wéi rén mǔ",
        "为人师": "wéi rén shī",
        "难为": "nán wéi",
        "自给自足": "zì jǐ zì zú",
        "给予": "jǐ yǔ",
        "供给": "gōng jǐ",
        "补给": "bǔ jǐ",
        "深恶痛绝": "shēn wù tòng jué",
        "憎恶": "zēng wù",
        "厌恶": "yàn wù",
        "可恶": "kě wù",
        "好恶": "hào wù",
        "称职": "chèn zhí",
        "称心": "chèn xīn",
        "对称": "duì chèn",
        "相称": "xiāng chèn",
        "发人深省": "fā rén shēn xǐng",
        "不省人事": "bù xǐng rén shì",
        "反省": "fǎn xǐng",
        "自省": "zì xǐng",
        "省悟": "xǐng wù",
        "设身处地": "shè shēn chǔ dì",
        "相处": "xiāng chǔ",
        "处于": "chǔ yú",
        "处境": "chǔ jìng",
        "处理": "chǔ lǐ",
        "处世": "chǔ shì",
        "惩处": "chéng chǔ",
        "处分": "chǔ fèn",
        "假性": "jiǎ xìng",
        "埋怨": "mán yuàn",
        "背负": "bēi fù",
        "数以万计": "shǔ yǐ wàn jì",
        "数不胜数": "shǔ bù shèng shǔ",
        "屈指可数": "qū zhǐ kě shǔ",
        "自吹自擂": "zì chuī zì léi",
        "重疾": "zhòng jí",
        "重担": "zhòng dàn",
        "重任": "zhòng rèn",
        "当作": "dàng zuò",
        "当成": "dàng chéng",
        "恰当": "qià dàng",
        "妥当": "tuǒ dàng",
        "上当": "shàng dàng",
        "剥削": "bō xuē",
        "削弱": "xuē ruò",
        "情不自禁": "qíng bù zì jīn",
        "忍俊不禁": "rěn jùn bù jīn",
        "禁不住": "jīn bù zhù",
        "宁可": "nìng kě",
        "宁愿": "nìng yuàn",
        "只得": "zhǐ děi",
        "不由自主地": "bù yóu zì zhǔ de",
        "不知不觉地": "bù zhī bù jué de",
        "肆无忌惮地": "sì wú jì dàn de",
        "无条件地": "wú tiáo jiàn de",
        "一点点地": "yī diǎn diǎn de",
        "一味地": "yī wèi de",
        "不停地": "bù tíng de",
        "默默地": "mò mò de",
        "悄悄地": "qiāo qiāo de",
        "拼命地": "pīn mìng de",
        "彻底地": "chè dǐ de",
        "深深地": "shēn shēn de",
        "自然地": "zì rán de",
        "慢慢地": "màn màn de",
        "轻轻地": "qīng qīng de",
        "静静地": "jìng jìng de",
        "狠狠地": "hěn hěn de",
        "冷冷地": "lěng lěng de",
        "傻傻地": "shǎ shǎ de",
        "乖乖地": "guāi guāi de",
        "暗暗地": "àn àn de",
        "盲目地": "máng mù de"
    ]

    private init() {
        sentenceCache.countLimit = 4000
        polyphonicCache.countLimit = 4000
    }

    func annotate(sentence: SentenceItem) -> [PinyinToken] {
        annotate(text: sentence.displayText, spokenText: sentence.spokenText)
    }

    func annotate(text: String, spokenText: String? = nil) -> [PinyinToken] {
        guard !text.isEmpty else { return [] }
        let cacheKey = "\(text)\u{001F}\(spokenText ?? "")" as NSString
        if let cached = sentenceCache.object(forKey: cacheKey) {
            return cached.tokens
        }

        let tokens = queue.sync { () -> [PinyinToken] in
            if let cached = sentenceCache.object(forKey: cacheKey) {
                return cached.tokens
            }
            ensureInitializedLocked()

            var result = runAnnotateLocked(text)
            if let spokenText, !spokenText.isEmpty, spokenText != text {
                let displayChars = Array(text)
                let spokenChars = Array(spokenText)
                if displayChars.count == spokenChars.count && result.count == displayChars.count {
                    var spokenTokens: [PinyinToken]?
                    for idx in 0..<displayChars.count {
                        let dCh = String(displayChars[idx])
                        let sCh = String(spokenChars[idx])
                        guard result[idx].isChinese,
                              dCh != sCh,
                              dCh != "一",
                              dCh != "不",
                              Self.isChineseChar(spokenChars[idx]) else {
                            continue
                        }
                        let candidates = runAllPinyinsLocked(for: dCh)
                        if candidates.count > 1 {
                            if spokenTokens == nil {
                                spokenTokens = runAnnotateLocked(spokenText)
                            }
                            if let spokenTokens, idx < spokenTokens.count {
                                let spokenPy = spokenTokens[idx].pinyin
                                if !spokenPy.isEmpty {
                                    result[idx] = PinyinToken(
                                        origin: result[idx].origin,
                                        pinyin: spokenPy,
                                        isChinese: true
                                    )
                                }
                            }
                        }
                    }
                }
            }

            sentenceCache.setObject(PinyinTokenArrayBox(result), forKey: cacheKey)
            return result
        }

        return tokens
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

    /// 异步预热整章拼音缓存，切换章节或开启儿童模式时即刻流畅。
    func preheat(alignment: ChapterAlignment) {
        let title = alignment.title
        let sentences = alignment.flattenedSentences()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            _ = self.annotate(text: title)
            for s in sentences {
                _ = self.annotate(sentence: s)
            }
        }
    }

    private func ensureInitializedLocked() {
        guard jsContext == nil else { return }
        guard let ctx = JSContext() else { return }
        ctx.evaluateScript("var globalThis = this; var self = this;")

        if let url = Bundle.main.url(forResource: "pinyin-pro.min", withExtension: "js"),
           let script = try? String(contentsOf: url, encoding: .utf8) {
            ctx.evaluateScript(script)
        }

        if let dictData = try? JSONSerialization.data(withJSONObject: Self.customPolyphoneDict, options: []),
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
            return res.map(function(item) {
                return {
                    origin: item.origin || '',
                    pinyin: item.isZh ? (item.pinyin || '') : '',
                    isZh: !!item.isZh
                };
            });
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
        guard let annotateFn,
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
        if tokens.isEmpty && !text.isEmpty {
            return text.map { ch in
                PinyinToken(origin: String(ch), pinyin: "", isChinese: Self.isChineseChar(ch))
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
        if let raw = multipleFn?.call(withArguments: [single])?.toArray() as? [String] {
            for py in raw where !py.isEmpty && !unique.contains(py) {
                unique.append(py)
            }
        }
        polyphonicCache.setObject(StringArrayBox(unique), forKey: key)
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
