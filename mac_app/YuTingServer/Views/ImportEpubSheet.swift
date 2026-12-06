import AppKit
import SwiftUI

struct ImportEpubSheet: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var onImported: (String) -> Void

    @State private var sourceURL: URL?
    @State private var bookId: String = ""
    @State private var authorGender: String = "unknown"
    @State private var refLang: String = ""
    @State private var autoGenerateIntro: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("导入电子书")
                .font(.title3.weight(.semibold))

            Form {
                HStack(spacing: 10) {
                    TextField("请选择本地 EPUB 或 PDF 文件", text: Binding(
                        get: { sourceURL?.path ?? "" },
                        set: { sourceURL = $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                    ))
                    .textFieldStyle(.roundedBorder)

                    Button("选择文件...") {
                        pickBook()
                    }
                }

                if sourceURL?.pathExtension.lowercased() == "pdf" {
                    Text("PDF 会保留每页原图。扫描页会在 Mac 上自动识别文字。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                TextField("书目目录 ID（英文/数字/下划线/连字符）", text: $bookId)
                    .textFieldStyle(.roundedBorder)

                let trimmedId = bookId.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedId.isEmpty && !YuTingPathSafety.isValidBookId(trimmedId) {
                    Text("目录 ID 须以字母或数字开头，仅允许字母、数字、点、下划线与连字符，且不能包含 ..")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Picker("作者性别（决定默认旁白音色）", selection: $authorGender) {
                    Text("自动判断 / 未知").tag("unknown")
                    Text("男性（默认沉稳男声）").tag("male")
                    Text("女性（默认知性女声）").tag("female")
                }

                TextField("参考原声语种（留空自动，如 japanese / chinese）", text: $refLang)
                    .textFieldStyle(.roundedBorder)

                Toggle("自动检索权威资料并生成「作者简介/写作背景」与「全书概览」", isOn: $autoGenerateIntro)
            }
            .formStyle(.grouped)

            HStack {
                Text("默认合成模型 \(store.config.ttsEngine.label)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") {
                    dismiss()
                }
                Button("开始解析") {
                    guard let url = sourceURL else { return }
                    let targetId = bookId.trimmingCharacters(in: .whitespacesAndNewlines)
                    store.importBook(
                        sourceURL: url,
                        bookId: targetId,
                        authorGender: authorGender,
                        refLang: refLang.trimmingCharacters(in: .whitespacesAndNewlines),
                        autoGenerateIntro: autoGenerateIntro
                    ) { newId in
                        onImported(newId)
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(BrandPalette.clownfishOrange)
                .disabled(
                    sourceURL == nil
                    || !YuTingPathSafety.isValidBookId(bookId.trimmingCharacters(in: .whitespacesAndNewlines))
                    || store.isRunningTask
                )
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            autoGenerateIntro = store.config.autoGenerateIntroOnImport
        }
        .onChange(of: sourceURL?.pathExtension.lowercased()) { _, fileExtension in
            if fileExtension == "pdf" { autoGenerateIntro = false }
        }
    }

    private func pickBook() {
        if let url = FilePanelHelper.pick(
            title: String(localized: "选择 EPUB 或 PDF 电子书"),
            chooseDirectories: false,
            chooseFiles: true,
            allowedTypes: [.epub, .pdf],
            initialDirectory: URL.documentsDirectory
        ) {
            sourceURL = url
            bookId = Self.suggestBookId(from: url)
        }
    }

    private static func suggestBookId(from url: URL) -> String {
        let rawTitle = url.deletingPathExtension().lastPathComponent
        let cleanTitle = rawTitle
            .components(separatedBy: CharacterSet(charactersIn: "()（）[]【】"))
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? rawTitle

        let mutable = NSMutableString(string: cleanTitle) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let latin = (mutable as String).lowercased()

        let normalized = latin.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII {
                return Character(scalar)
            }
            return "_"
        }
        let slug = String(normalized)
            .replacingOccurrences(of: "_+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))

        if slug.count >= 3 {
            return String(slug.prefix(48))
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmm"
        return "book_\(formatter.string(from: Date()))"
    }
}
