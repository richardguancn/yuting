import SwiftUI

enum SidebarTab: String, CaseIterable, Identifiable {
    case server = "局域网服务"
    case workshop = "书库与合成"
    case models = "模型与配置"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .server: return String(localized: "局域网服务")
        case .workshop: return String(localized: "书库与合成")
        case .models: return String(localized: "模型与配置")
        }
    }

    var systemImage: String {
        switch self {
        case .server: return "antenna.radiowaves.left.and.right"
        case .workshop: return "books.vertical"
        case .models: return "slider.horizontal.3"
        }
    }
}

struct MainWindowView: View {
    @ObservedObject var store: AppStore
    @State private var selectedTab: SidebarTab = .server

    var body: some View {
        NavigationSplitView {
            List(SidebarTab.allCases, selection: $selectedTab) { tab in
                Label(tab.displayName, systemImage: tab.systemImage)
                    .tag(tab)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 195, max: 230)
            .safeAreaInset(edge: .bottom) {
                sidebarStatusFooter
            }
        } detail: {
            switch selectedTab {
            case .server:
                ServerDashboardView(store: store)
            case .workshop:
                LibraryWorkshopView(store: store)
            case .models:
                ModelSettingsView(store: store)
            }
        }
        .tint(BrandPalette.clownfishOrange)
    }

    private var sidebarStatusFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 8) {
                Circle()
                    .fill(store.serverState.statusColor)
                    .frame(width: 8, height: 8)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }
            if let prog = store.taskProgress {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(prog.chapterId.isEmpty ? prog.taskKind.displayName : String(localized: "合成 \(prog.chapterId)"))
                        .font(.caption2)
                        .foregroundStyle(BrandPalette.clownfishOrange)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    private var statusText: String {
        switch store.serverState {
        case .running(let port): return String(localized: "服务运行中 :\(port)")
        case .starting: return String(localized: "正在启动服务...")
        case .failed: return String(localized: "服务启动失败")
        case .stopped: return String(localized: "服务已停止")
        }
    }
}
