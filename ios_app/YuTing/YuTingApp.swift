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
            .environment(\.locale, settings.appLanguage.resolvedLocale)
            .onAppear {
                player.attach(library: library, settings: settings, stats: stats)
                p2p.attach(library: library, player: player)
            }
            .onOpenURL { url in
                guard url.pathExtension.lowercased() == "yutingbook" else { return }
                Task {
                    if let manifest = await library.importPackageFile(from: url) {
                        player.refreshBook(manifest)
                        importAlertMessage = String(localized: "已成功导入《\(manifest.title)》到你的书架。")
                    } else {
                        importAlertMessage = String(localized: "导入离线书籍包失败：\(library.errorMessage ?? "")")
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
