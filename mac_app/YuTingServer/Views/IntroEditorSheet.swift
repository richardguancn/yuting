import SwiftUI

struct IntroEditorSheet: View {
    @ObservedObject var store: AppStore
    let book: LocalBookSummary
    @Environment(\.dismiss) private var dismiss

    @State private var authorDoc: IntroScriptDoc
    @State private var overviewDoc: IntroScriptDoc
    @State private var activeTab: Int = 0
    @State private var isGenerating: Bool = false

    init(store: AppStore, book: LocalBookSummary) {
        self.store = store
        self.book = book
        let loaded = store.loadIntroScripts(for: book)
        _authorDoc = State(initialValue: loaded.author)
        _overviewDoc = State(initialValue: loaded.overview)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            Picker("", selection: $activeTab) {
                Text("导读一 · 作者简介与写作背景").tag(0)
                Text("导读二 · 全书概览").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            if activeTab == 0 {
                authorTabContent
            } else {
                overviewTabContent
            }

            Divider()
            footerBar
        }
        .frame(width: 680, height: 600)
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("导读文稿管理 · 《\(book.dto.title)》")
                    .font(.headline)
                Text("作者：\(book.dto.author) · 将生成为 00_author 与 01_overview 章节排在正文之前")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                isGenerating = true
                let gender = authorDoc.authorGender ?? book.dto.authorGender
                store.generateIntro(for: book, authorGenderOverride: gender, force: true) { ok in
                    isGenerating = false
                    if ok {
                        let reloaded = store.loadIntroScripts(for: book)
                        authorDoc = reloaded.author
                        overviewDoc = reloaded.overview
                    }
                }
            } label: {
                if isGenerating {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在检索生成...")
                    }
                } else {
                    Label("联网自动生成", systemImage: "sparkles")
                }
            }
            .buttonStyle(.bordered)
            .disabled(isGenerating || store.isRunningTask)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var authorTabContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("章节标题")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField("作者简介：...", text: $authorDoc.title)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("作者性别（回退音色）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Picker("", selection: Binding(
                            get: { authorDoc.authorGender ?? "unknown" },
                            set: { authorDoc.authorGender = $0 }
                        )) {
                            Text("未知").tag("unknown")
                            Text("男声").tag("male")
                            Text("女声").tag("female")
                        }
                        .labelsHidden()
                        .frame(width: 110)
                    }
                }

                Text("建议包含两部分：1）作者生平与代表作履历；2）作者创作本书的缘起、时代背景与写作初衷。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                paragraphListEditor(paragraphs: $authorDoc.paragraphs)

                if let sources = authorDoc.sources, !sources.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("参考资料来源")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(sources, id: \.self) { src in
                            Text("• \(src)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(20)
        }
    }

    private var overviewTabContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("章节标题")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("全书概览：...", text: $overviewDoc.title)
                        .textFieldStyle(.roundedBorder)
                }

                Text("建议涵盖：全书聚焦的核心问题、各编/各章逻辑结构与收听收获。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                paragraphListEditor(paragraphs: $overviewDoc.paragraphs)
            }
            .padding(20)
        }
    }

    private func paragraphListEditor(paragraphs: Binding<[IntroParagraphDraft]>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(paragraphs) { $item in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Picker("", selection: $item.kind) {
                            Text("标题").tag("heading")
                            Text("正文").tag("body")
                            Text("引语").tag("quote")
                        }
                        .labelsHidden()
                        .frame(width: 90)

                        Spacer()

                        Button(role: .destructive) {
                            paragraphs.wrappedValue.removeAll(where: { $0.id == item.id })
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .disabled(paragraphs.wrappedValue.count <= 1)
                    }

                    TextEditor(text: $item.text)
                        .font(.body)
                        .frame(minHeight: item.kind == "heading" ? 36 : 78)
                        .padding(6)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                        )
                }
            }

            Button {
                paragraphs.wrappedValue.append(IntroParagraphDraft(kind: "body", text: ""))
            } label: {
                Label("新增段落", systemImage: "plus")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var footerBar: some View {
        HStack {
            Text("保存后将自动生成句子级对齐骨架并排在章节列表最前面")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("取消") {
                dismiss()
            }
            Button("保存并同步到章节") {
                store.saveIntroScripts(for: book, author: authorDoc, overview: overviewDoc) { _ in
                    dismiss()
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(BrandPalette.clownfishOrange)
            .disabled(store.isRunningTask)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}
