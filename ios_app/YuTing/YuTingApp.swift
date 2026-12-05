import SwiftUI

@main
struct YuTingApp: App {
    @StateObject private var library = BookLibraryStore()
    @StateObject private var settings = ReadingSettingsStore()
    @StateObject private var stats = ReadingStatsStore()
    @StateObject private var highlights = HighlightStore()
    @StateObject private var vocabulary = VocabularyStore()
    @StateObject private var player = AudioPlayerManager()
    @StateObject private var sync = SyncService()
    @StateObject private var p2p = P2PTransferService()

    @State private var importAlertMessage: String?

    var body: some Scene {
        WindowGroup {
            BookshelfView(
                library: library,
                settings: settings,
                stats: stats,
                highlights: highlights,
                vocabulary: vocabulary,
                player: player,
                sync: sync,
                p2p: p2p
            )
            .onAppear {
                player.attach(library: library, settings: settings, stats: stats)
                p2p.attach(library: library, player: player)
            }
            .onOpenURL { url in
                guard url.pathExtension.lowercased() == "yutingbook" else { return }
                Task {
                    do {
                        let manifest = try await BookPackageArchiver.importPackage(
                            from: url,
                            rootDirectory: library.rootDirectory
                        ) { _ in }
                        library.reload()
                        if let updated = library.books.first(where: { $0.bookId == manifest.bookId }) {
                            player.refreshBook(updated)
                        }
                        importAlertMessage = "已成功导入《\(manifest.title)》到你的书架。"
                    } catch {
                        importAlertMessage = "导入离线书籍包失败：\(error.localizedDescription)"
                    }
                }
            }
            .alert("离线书籍包", isPresented: Binding(
                get: { importAlertMessage != nil },
                set: { if !$0 { importAlertMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(importAlertMessage ?? "")
            }
        }
    }
}
