import SwiftUI

struct ServerSyncView: View {
    @ObservedObject var sync: SyncService
    @ObservedObject var library: BookLibraryStore
    @ObservedObject var settings: ReadingSettingsStore
    @ObservedObject var player: AudioPlayerManager
    @Environment(\.dismiss) private var dismiss

    private static let macDownloadURL = URL(string: "https://github.com/richardguancn/yuting/releases/latest")!

    private var hasServerAddress: Bool {
        !settings.serverURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        AppNavigationView {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Mac 书库地址")
                            .font(.subheadline.weight(.semibold))

                        HStack(spacing: 10) {
                            TextField("例如 192.168.1.20:8765", text: $settings.serverURLString)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .textFieldStyle(.roundedBorder)

                            Button {
                                Task { await sync.fetchBooks(from: settings.serverURLString) }
                            } label: {
                                if sync.isLoadingList {
                                    ProgressView()
                                        .frame(width: 62)
                                } else {
                                    Text("连接")
                                        .fontWeight(.semibold)
                                        .frame(width: 62)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BrandPalette.clownfishOrange)
                            .disabled(!hasServerAddress || sync.isLoadingList || sync.downloadingBookId != nil)
                        }

                        Text("在 Mac 上开启鱼听书库服务，并让手机和 Mac 连接同一网络。下载时屏幕会保持常亮，中断后可继续。")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Link(destination: Self.macDownloadURL) {
                            Label("下载 Mac 版", systemImage: "desktopcomputer.and.arrow.down")
                                .font(.subheadline.weight(.semibold))
                        }
                        .tint(BrandPalette.clownfishOrange)
                    }
                    .padding(.vertical, 4)
                }

                if let err = sync.connectionError {
                    Section {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section("Mac 上的可下载有声书") {
                    if sync.remoteBooks.isEmpty {
                        Text("点击上方“连接”拉取 Mac 书库列表。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(sync.remoteBooks) { remote in
                            remoteBookRow(remote)
                        }
                    }
                }
            }
            .navigationTitle("Mac 局域网传书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                if hasServerAddress && sync.remoteBooks.isEmpty {
                    await sync.fetchBooks(from: settings.serverURLString)
                }
                sync.refreshUnfinishedDownloads(for: sync.remoteBooks, store: library)
            }
            .onValueChange(of: sync.remoteBooks.map(\.bookId)) { _ in
                sync.refreshUnfinishedDownloads(for: sync.remoteBooks, store: library)
            }
        }
    }

    @ViewBuilder
    private func remoteBookRow(_ remote: RemoteBookDTO) -> some View {
        let localBook = library.books.first(where: { $0.bookId == remote.bookId })
        let localReadyCount = localBook.map { library.downloadedChapterCount(for: $0) } ?? 0
        let readableCount = remote.chapters.filter(\.canDownload).count
        let localReadableCount = localBook.map { library.readableChapterCount(for: $0) } ?? 0
        let voiceVersions = remote.voiceVersions ?? []
        let audioCount = Set((remote.chapters + voiceVersions.flatMap(\.chapters)).filter(\.ready).map(\.id)).count
        let audioSize = TimeFormatter.fileSizeSummary(bytes: remote.totalBytes + remote.voiceAudioBytes)
        let summary = audioCount > 0
            ? String(localized: "可阅读 \(readableCount) 章 · 音频 \(audioCount) 章 · \(audioSize)")
            : String(localized: "可阅读 \(readableCount) 章")
        let hasNewVoiceAudio = voiceVersions.contains { version in
            guard let chapters = localBook?.voiceVersions?.first(where: { $0.id == version.id })?.chapters else {
                return true
            }
            return version.chapters.filter(\.ready).contains { remoteChapter in
                guard let localChapter = chapters.first(where: { $0.id == remoteChapter.id }) else { return true }
                return !library.isChapterDownloaded(bookId: remote.bookId, chapter: localChapter)
            }
        }
        let needsUpdate = localReadableCount < readableCount || localReadyCount < remote.readyChapters || hasNewVoiceAudio
        let isDownloadingThis = sync.downloadingBookId == remote.bookId
        let canResume = sync.unfinishedBookIds.contains(remote.bookId)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(remote.title)
                        .font(.headline)
                        .lineLimit(2)

                    Text(remote.author)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if !voiceVersions.isEmpty {
                        Text(String(localized: "附加音色 \(ListFormatter.localizedString(byJoining: voiceVersions.map(\.label)))"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    if localReadableCount > 0 {
                        Text("手机已离线 \(localReadableCount) 章")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(BrandPalette.oceanTeal)
                    }
                }

                Spacer()

                if isDownloadingThis {
                    Button("暂停") { sync.pauseDownload() }
                        .buttonStyle(.bordered)
                        .tint(BrandPalette.clownfishOrange)
                        .accessibilityLabel("暂停下载《\(remote.title)》")
                } else {
                    Button {
                        Task {
                            await sync.syncBook(remote, serverString: settings.serverURLString, store: library)
                            if let updated = library.books.first(where: { $0.bookId == remote.bookId }) {
                                player.refreshBook(updated)
                            }
                        }
                    } label: {
                        if canResume {
                            Text("继续下载")
                                .fontWeight(.semibold)
                        } else if localReadableCount == 0 {
                            Text("下载")
                                .fontWeight(.semibold)
                        } else if needsUpdate {
                            Text("更新")
                                .fontWeight(.semibold)
                        } else {
                            Text("重新同步")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(!canResume && !needsUpdate && localReadableCount > 0 ? .secondary : BrandPalette.clownfishOrange)
                    .disabled(sync.isLoadingList || sync.downloadingBookId != nil || (readableCount == 0 && voiceVersions.isEmpty))
                }
            }

            if isDownloadingThis {
                SyncActiveProgressRow(progress: sync.activeProgress, bookId: remote.bookId)
            } else {
                downloadDetails(sync.downloadStatuses[remote.bookId], canResume: canResume, needsUpdate: needsUpdate)
            }
        }
        .padding(.vertical, 6)
        .animation(.easeInOut(duration: 0.2), value: isDownloadingThis)
    }

    @ViewBuilder
    private func downloadDetails(_ status: SyncService.DownloadStatus?, canResume: Bool, needsUpdate: Bool) -> some View {
        switch status {
        case .downloading:
            EmptyView()
        case let .paused(message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(.red)
        case .completed:
            if !needsUpdate {
                Label("已完成离线同步", systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(BrandPalette.oceanTeal)
            }
        case nil:
            if canResume {
                Text("已保存下载进度")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct SyncActiveProgressRow: View {
    @ObservedObject var progress: SyncTransferProgress
    let bookId: String

    var body: some View {
        if progress.bookId == bookId {
            if let value = progress.progress {
                VStack(alignment: .leading, spacing: 5) {
                    ProgressView(value: value)
                        .tint(BrandPalette.clownfishOrange)
                        .accessibilityLabel("下载进度")
                    Text(progress.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView(progress.message)
                    .controlSize(.small)
                    .tint(BrandPalette.clownfishOrange)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
