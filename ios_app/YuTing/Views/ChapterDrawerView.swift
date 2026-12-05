import SwiftUI

struct ChapterDrawerView: View {
    let book: BookManifest
    let currentChapterId: String?
    @ObservedObject var library: BookLibraryStore
    @ObservedObject var stats: ReadingStatsStore
    @ObservedObject var highlights: HighlightStore
    var isChildMode: Bool = false
    var playbackChapters: [ChapterMeta]? = nil
    let onSelect: (ChapterMeta) -> Void
    let onSelectHighlight: (BookHighlight) -> Void
    let onShareHighlight: (BookHighlight) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: DrawerTab = .chapters

    private enum DrawerTab: Hashable {
        case chapters
        case highlights
    }

    private var guideChapters: [ChapterMeta] {
        (playbackChapters ?? book.chapters).filter { $0.kind.isGuide }
    }

    private var bodyChapters: [ChapterMeta] {
        (playbackChapters ?? book.chapters).filter { !$0.kind.isGuide }
    }

    private var bookHighlights: [BookHighlight] {
        highlights.highlights(for: book.bookId)
    }

    var body: some View {
        AppNavigationView {
            VStack(spacing: 0) {
                if !isChildMode {
                    Picker("视图切换", selection: $selectedTab) {
                        Text("目录").tag(DrawerTab.chapters)
                        Text("本书划线 (\(bookHighlights.count))").tag(DrawerTab.highlights)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }

                if selectedTab == .chapters || isChildMode {
                    chaptersList
                } else {
                    highlightsList
                }
            }
            .navigationTitle((selectedTab == .chapters || isChildMode) ? "目录" : "本书划线")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private var chaptersList: some View {
        let completedCount = stats.completedChapterCount(for: book)
        let isBookFinished = stats.isBookFinished(book.bookId)

        return List {
            if !isChildMode {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(isBookFinished ? "全书已听完" : "已听完 \(completedCount)/\(book.chapters.count) 章")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(isBookFinished ? BrandPalette.clownfishOrange : .primary)
                            Text("播完最后一章或手动标记后将显示完读徽章")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(isBookFinished ? "取消完读" : "标为已听完") {
                            stats.toggleBookFinished(book: book)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .tint(isBookFinished ? .secondary : BrandPalette.clownfishOrange)
                    }
                    .padding(.vertical, 2)
                }
            }

            if !guideChapters.isEmpty {
                Section("导读（了解作者与全书脉络）") {
                    ForEach(guideChapters) { ch in
                        chapterRow(ch)
                    }
                }
            }
            Section("正文目录") {
                ForEach(bodyChapters) { ch in
                    chapterRow(ch)
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private var highlightsList: some View {
        Group {
            if bookHighlights.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "highlighter")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary.opacity(0.6))
                    Text("这本书还没有划线")
                        .font(.headline)
                    Text("阅读正文时长按任意句子即可划线、写想法或生成精美书摘分享卡。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 36)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemGroupedBackground))
            } else {
                List {
                    ForEach(bookHighlights) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 10) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(item.color.swatchColor)
                                    .frame(width: 3.5)

                                VStack(alignment: .leading, spacing: 6) {
                                    Text(item.quoteText)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineSpacing(4)

                                    if let note = item.note, !note.isEmpty {
                                        Text("想法：\(note)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }

                                    HStack {
                                        Text("\(item.chapterTitle) · \(TimeFormatter.string(fromMs: item.audioStartMs))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Button {
                                            onShareHighlight(item)
                                        } label: {
                                            Label("分享", systemImage: "square.and.arrow.up")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(BrandPalette.clownfishOrange)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            onSelectHighlight(item)
                            dismiss()
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                highlights.delete(id: item.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
    }

    @ViewBuilder
    private func chapterRow(_ ch: ChapterMeta) -> some View {
        let downloaded = library.isChapterDownloaded(bookId: book.bookId, chapter: ch)
        let readable = library.isChapterReadable(bookId: book.bookId, chapter: ch)
        let isCurrent = ch.id == currentChapterId
        let isCompleted = stats.isChapterCompleted(bookId: book.bookId, chapterId: ch.id)

        Button {
            if readable {
                onSelect(ch)
                dismiss()
            }
        } label: {
            HStack(spacing: 12) {
                Text(ch.kind.badgeText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isCurrent ? .white : BrandPalette.oceanTeal)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        isCurrent ? BrandPalette.clownfishOrange : BrandPalette.oceanTeal.opacity(0.12),
                        in: Capsule()
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(ch.title)
                        .font(.body.weight(isCurrent ? .semibold : .regular))
                        .foregroundStyle(readable ? (isCurrent ? BrandPalette.clownfishOrange : .primary) : .secondary)
                        .lineLimit(2)

                    Text(downloaded ? TimeFormatter.durationSummary(ms: ch.durationMs) + " · \(ch.sentenceCount) 句" : (readable ? "可阅读" : "未下载"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if isCurrent {
                    Image(systemName: downloaded ? "speaker.wave.2.fill" : "book")
                        .foregroundStyle(BrandPalette.clownfishOrange)
                } else if isCompleted {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(BrandPalette.oceanTeal)
                } else if !readable {
                    Image(systemName: "icloud.and.arrow.down")
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 4)
        }
        .disabled(!readable)
    }
}
