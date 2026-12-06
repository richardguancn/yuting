import SwiftUI

struct VocabularyBookView: View {
    @ObservedObject var vocabulary: VocabularyStore
    var onJumpToBook: ((SavedCharacter) -> Void)? = nil

    @ObservedObject private var speech = CharacterSpeechService.shared
    @State private var filter: VocabFilter = .learning
    @State private var selectedItem: SavedCharacter?

    private enum VocabFilter: String, CaseIterable, Identifiable {
        case learning
        case mastered
        case all

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .learning: return String(localized: "待学习")
            case .mastered: return String(localized: "已认识")
            case .all: return String(localized: "全部")
            }
        }
    }

    private let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 14)
    ]

    private var filteredItems: [SavedCharacter] {
        switch filter {
        case .learning:
            return vocabulary.items.filter { !$0.isMastered }
        case .mastered:
            return vocabulary.items.filter { $0.isMastered }
        case .all:
            return vocabulary.items
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("筛选", selection: $filter) {
                ForEach(VocabFilter.allCases) { item in
                    Text(item.displayName).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if filteredItems.isEmpty {
                emptyView
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(filteredItems) { item in
                            vocabCard(item)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("我的生字本")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $selectedItem) { item in
            SavedCharacterDetailSheet(
                item: item,
                vocabulary: vocabulary,
                onJumpToBook: onJumpToBook
            )
        }
        .onDisappear {
            speech.stop()
        }
    }

    private var emptyView: some View {
        EmptyStatePlaceholder(
            systemImage: "character.book.closed.zh",
            iconSize: 54,
            iconColor: BrandPalette.clownfishOrange.opacity(0.85),
            title: filter == .learning ? String(localized: "暂时没有待学习的生字") : String(localized: "生字本还是空的"),
            subtitle: String(localized: "读书时点击不认识的汉字，点一下“加入生字本”，就会出现在这里。")
        )
    }

    private func vocabCard(_ item: SavedCharacter) -> some View {
        VStack(spacing: 10) {
            HStack {
                Text(item.bookTitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button {
                    speech.speak(item.character, rate: 0.34)
                } label: {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.caption)
                        .padding(7)
                        .background(BrandPalette.clownfishOrange.opacity(0.14), in: Circle())
                        .foregroundStyle(BrandPalette.clownfishOrange)
                }
                .buttonStyle(.plain)
            }

            PinyinSiXianGeView(
                pinyin: item.pinyin.isEmpty ? "—" : item.pinyin,
                fontSize: 22,
                height: 44
            )
            .padding(.horizontal, 8)

            TianZiGeCharView(character: item.character, boxSize: 92, fontSize: 56)

            Button {
                vocabulary.toggleMastered(id: item.id)
            } label: {
                Label(
                    item.isMastered ? String(localized: "已认识") : String(localized: "我认识啦"),
                    systemImage: item.isMastered ? "checkmark.circle.fill" : "circle"
                )
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(
                    item.isMastered ? BrandPalette.oceanTeal.opacity(0.15) : BrandPalette.clownfishOrange.opacity(0.12),
                    in: Capsule()
                )
                .foregroundStyle(item.isMastered ? BrandPalette.oceanTeal : BrandPalette.clownfishOrange)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .onTapGesture {
            selectedItem = item
        }
    }
}

private struct SavedCharacterDetailSheet: View {
    let item: SavedCharacter
    @ObservedObject var vocabulary: VocabularyStore
    var onJumpToBook: ((SavedCharacter) -> Void)?

    @Environment(\.dismiss) private var dismiss

    private var liveItem: SavedCharacter {
        vocabulary.items.first(where: { $0.id == item.id }) ?? item
    }

    var body: some View {
        CharacterLearningCardContainer(
            navTitle: String(localized: "生字复习"),
            character: liveItem.character,
            pinyin: liveItem.pinyin,
            allPinyins: liveItem.allPinyins,
            contextTitle: String(localized: "出处：《\(liveItem.bookTitle)》"),
            contextSentence: liveItem.contextSentence,
            speakButtonTitle: String(localized: "读一读")
        ) {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        vocabulary.toggleMastered(id: liveItem.id)
                    } label: {
                        Label(
                            liveItem.isMastered ? String(localized: "移回待学习") : String(localized: "标为已认识"),
                            systemImage: liveItem.isMastered ? "arrow.uturn.backward" : "checkmark.seal.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(BrandPalette.oceanTeal.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(BrandPalette.oceanTeal)
                    }
                    .buttonStyle(.plain)

                    if let onJumpToBook {
                        Button {
                            let chosen = liveItem
                            dismiss()
                            onJumpToBook(chosen)
                        } label: {
                            Label("去原书听", systemImage: "book.fill")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(BrandPalette.oceanTeal, in: RoundedRectangle(cornerRadius: 12))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Button(role: .destructive) {
                    vocabulary.delete(id: liveItem.id)
                    dismiss()
                } label: {
                    Label("从生字本移除", systemImage: "trash")
                        .font(.footnote.weight(.medium))
                        .padding(.vertical, 8)
                }
            }
        }
    }
}
