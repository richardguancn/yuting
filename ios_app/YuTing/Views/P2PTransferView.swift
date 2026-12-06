import MultipeerConnectivity
import SwiftUI

struct P2PTransferView: View {
    @ObservedObject var p2p: P2PTransferService
    @ObservedObject var library: BookLibraryStore
    var preselectedBook: BookManifest? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var transferMode: TransferMode = .nearbyP2P
    @State private var selectedBookId: String?
    @State private var selectedChapterIds: Set<String> = []
    @State private var isExportingPackage = false
    @StateObject private var exportState = P2PExportProgressModel()
    @State private var exportedFileURL: URL?
    @State private var showExportShareSheet = false
    @State private var localError: String?

    private enum TransferMode: Hashable {
        case nearbyP2P
        case offlinePackage
    }

    private var selectedBook: BookManifest? {
        if let id = selectedBookId, let found = library.books.first(where: { $0.bookId == id }) {
            return found
        }
        return preselectedBook ?? library.books.first
    }

    var body: some View {
        AppNavigationView {
            VStack(spacing: 0) {
                Picker("传书方式", selection: $transferMode) {
                    Text("面对面 P2P 直传").tag(TransferMode.nearbyP2P)
                    Text("异地离线包分享").tag(TransferMode.offlinePackage)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                List {
                    if let err = p2p.errorMessage ?? localError {
                        Section {
                            Label(err, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }

                    if let status = p2p.statusMessage {
                        Section {
                            Label(status, systemImage: "dot.radiowaves.left.and.right")
                                .font(.footnote)
                                .foregroundStyle(BrandPalette.oceanTeal)
                        }
                    }

                    if transferMode == .nearbyP2P {
                        p2pSection
                    } else {
                        offlinePackageSection
                    }

                    bookPickerSection
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("P2P 点对点传书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                if selectedBookId == nil {
                    selectedBookId = preselectedBook?.bookId ?? library.books.first?.bookId
                }
                syncDefaultChapters()
                p2p.startDiscovery()
            }
            .onDisappear {
                if p2p.activeTransfer == nil {
                    p2p.stopDiscovery()
                }
            }
            .onValueChange(of: selectedBookId) { _ in
                syncDefaultChapters()
            }
            .alert("收到 P2P 传书请求", isPresented: Binding(
                get: { p2p.incomingOffer != nil },
                set: { _ in }
            )) {
                Button("拒绝", role: .cancel) {
                    p2p.respondToOffer(accept: false)
                }
                Button("接收并离线保存") {
                    p2p.respondToOffer(accept: true)
                }
            } message: {
                if let offer = p2p.incomingOffer {
                    Text("「\(offer.peer.displayName)」想向你发送《\(offer.bookTitle)》（共 \(offer.chapterCount) 章，约 \(TimeFormatter.fileSizeSummary(bytes: Int(offer.totalBytes)))）。已有的相同章节将自动跳过。")
                }
            }
            .sheet(isPresented: $showExportShareSheet) {
                if let exportedFileURL {
                    ActivityShareSheet(items: [exportedFileURL])
                }
            }
        }
    }

    @ViewBuilder
    private var p2pSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("本机名称：\(p2p.localPeerID.displayName)", systemImage: "iphone.radiowaves.left.and.right")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Circle()
                        .fill(p2p.isActive ? Color.green : Color.secondary)
                        .frame(width: 8, height: 8)
                }
                Text("基于 Apple 点对点（Wi-Fi Direct + 蓝牙）技术直接传输书籍与音频，无需服务器或公网。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }

        if let transfer = p2p.activeTransfer {
            P2PActiveTransferSection(
                transfer: transfer,
                progress: p2p.transferProgress,
                onCancel: { p2p.cancelActiveTransfer() }
            )
        }

        Section("附近「鱼听」设备") {
            if p2p.discoveredPeers.isEmpty && p2p.connectedPeers.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("请让好友也在「鱼听」中打开此页面...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } else {
                ForEach(p2p.connectedPeers, id: \.self) { peer in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.displayName)
                                .font(.subheadline.weight(.semibold))
                            Text("已建立点对点加密连接")
                                .font(.caption2)
                                .foregroundStyle(.green)
                        }
                        Spacer()
                        Button {
                            if let book = selectedBook {
                                p2p.sendBook(book, chapterIds: selectedChapterIds, to: peer)
                            }
                        } label: {
                            Text("发送书籍")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BrandPalette.clownfishOrange)
                        .disabled(selectedBook == nil || selectedChapterIds.isEmpty || p2p.activeTransfer != nil)
                    }
                }

                ForEach(p2p.discoveredPeers.filter { !p2p.connectedPeers.contains($0) }, id: \.self) { peer in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.displayName)
                                .font(.subheadline)
                            Text("点击配对连接")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("连接") {
                            p2p.invitePeer(peer)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .tint(BrandPalette.oceanTeal)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var offlinePackageSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Text("异地好友传输（.yutingbook 离线包）")
                    .font(.subheadline.weight(.semibold))

                Text("当双方不在同一地点时，可将书籍、对齐文本与音频打包为 `.yutingbook` 文件发给对方（微信 / AirDrop / 文件）；对方点击即可直接用「鱼听」打开导入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if isExportingPackage {
                    P2PExportProgressRow(state: exportState)
                }

                Button {
                    exportAndSharePackage()
                } label: {
                    Label("打包并分享给好友", systemImage: "shippingbox.and.arrow.backward.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(BrandPalette.clownfishOrange)
                .disabled(selectedBook == nil || selectedChapterIds.isEmpty || isExportingPackage)
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var bookPickerSection: some View {
        Section("选择要分享的书籍与章节") {
            if library.books.isEmpty {
                Text("本地书架暂无已离线书籍。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Picker("书籍", selection: $selectedBookId) {
                    ForEach(library.books) { item in
                        Text(item.title).tag(Optional(item.bookId))
                    }
                }

                if let book = selectedBook {
                    let downloadedChapters = book.chapters.filter {
                        library.isChapterReadable(bookId: book.bookId, chapter: $0)
                    }

                    HStack {
                        Text("已选 \(selectedChapterIds.count)/\(downloadedChapters.count) 个已离线章节")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(selectedChapterIds.count == downloadedChapters.count ? String(localized: "全不选") : String(localized: "全选")) {
                            if selectedChapterIds.count == downloadedChapters.count {
                                selectedChapterIds.removeAll()
                            } else {
                                selectedChapterIds = Set(downloadedChapters.map(\.id))
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(BrandPalette.oceanTeal)
                        .disabled(downloadedChapters.isEmpty)
                    }

                    ForEach(downloadedChapters) { ch in
                        let checked = selectedChapterIds.contains(ch.id)
                        Button {
                            if checked {
                                selectedChapterIds.remove(ch.id)
                            } else {
                                selectedChapterIds.insert(ch.id)
                            }
                        } label: {
                            HStack {
                                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(checked ? BrandPalette.clownfishOrange : .secondary)
                                    .animation(.easeInOut(duration: 0.15), value: checked)
                                Text(ch.title)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Text(TimeFormatter.durationSummary(ms: ch.durationMs))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func syncDefaultChapters() {
        guard let book = selectedBook else {
            selectedChapterIds = []
            return
        }
        selectedChapterIds = Set(
            book.chapters
                .filter { library.isChapterReadable(bookId: book.bookId, chapter: $0) }
                .map(\.id)
        )
    }

    private func exportAndSharePackage() {
        guard let book = selectedBook else { return }
        localError = nil
        isExportingPackage = true
        exportState.progress = 0
        let bookDir = library.bookDirectory(for: book.bookId)
        let chapterSet = selectedChapterIds
        let throttle = ExportProgressThrottle()

        Task {
            do {
                let url = try await BookPackageArchiver.exportPackage(
                    book: book,
                    chapterIds: chapterSet,
                    bookDirectory: bookDir
                ) { prog in
                    guard throttle.shouldEmit(progress: prog) else { return }
                    Task { @MainActor in
                        exportState.progress = prog
                    }
                }
                isExportingPackage = false
                exportedFileURL = url
                showExportShareSheet = true
            } catch {
                isExportingPackage = false
                localError = error.localizedDescription
            }
        }
    }
}

@MainActor
private final class P2PExportProgressModel: ObservableObject {
    @Published var progress: Double = 0
}

private final class ExportProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastUptime: TimeInterval = 0

    func shouldEmit(progress: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if progress >= 1.0 || now - lastUptime >= 0.12 {
            lastUptime = now
            return true
        }
        return false
    }
}

private struct P2PActiveTransferSection: View {
    let transfer: P2PTransferState
    @ObservedObject var progress: P2PTransferProgress
    let onCancel: () -> Void

    var body: some View {
        Section(transfer.direction == .sending ? String(localized: "正在发送") : String(localized: "正在接收")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(transfer.bookTitle)
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(Int(round(progress.fraction * 100)))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(BrandPalette.clownfishOrange)
                }

                ProgressView(value: progress.fraction)
                    .tint(BrandPalette.clownfishOrange)

                HStack {
                    Text("\(progress.completedFiles)/\(progress.totalFiles) 文件 · \(progress.currentFileName)")
                        .lineLimit(1)
                    Spacer()
                    if progress.speedBytesPerSec > 0 {
                        Text(String(format: "%.1f MB/s", progress.speedBytesPerSec / (1024 * 1024)))
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                Button("取消传输", role: .destructive) {
                    onCancel()
                }
                .font(.caption.weight(.semibold))
            }
            .padding(.vertical, 4)
        }
    }
}

private struct P2PExportProgressRow: View {
    @ObservedObject var state: P2PExportProgressModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: state.progress)
                .tint(BrandPalette.clownfishOrange)
            Text("正在打包离线书籍... \(Int(round(state.progress * 100)))%")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}
