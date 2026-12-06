import AppKit
import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var store: AppStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle()
                    .fill(store.serverState.statusColor)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text("鱼听书库服务")
                        .font(.headline)
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                Button(store.isServerRunning ? String(localized: "停止") : String(localized: "启动")) {
                    if store.isServerRunning {
                        store.stopServer()
                    } else {
                        store.startServer()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(store.isServerRunning ? .secondary : BrandPalette.clownfishOrange)
                .controlSize(.small)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("iOS 鱼听连接地址")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    Text(store.primaryConnectURL)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                    Spacer()
                    CopyAddressButton(value: store.primaryConnectURL) {
                        store.copyToPasteboard($0)
                    }
                }

                Text("共 \(store.books.count) 本书 · 可同步 \(store.books.reduce(0) { $0 + $1.dto.readyChapters }) 章节")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let prog = store.taskProgress {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("\(prog.taskKind.displayName)：\(prog.chapterId.isEmpty ? prog.bookId : prog.chapterId)")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        Button("停止") {
                            store.cancelCurrentTask()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    if prog.total > 0 {
                        ProgressView(value: prog.fraction)
                            .tint(BrandPalette.clownfishOrange)
                        Text("\(prog.current)/\(prog.total) · \(prog.previewText)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }

            Divider()

            HStack {
                Button("打开主窗口") {
                    openWindow(id: "main")
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.bordered)

                Button("书库目录") {
                    store.openAudiobooksInFinder()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("退出") {
                    store.shutdown()
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    private var statusSubtitle: String {
        switch store.serverState {
        case .running(let port):
            return String(localized: "运行中 · 端口 \(port)")
        case .starting:
            return String(localized: "正在启动...")
        case .failed(let msg):
            return msg
        case .stopped:
            return String(localized: "已停止")
        }
    }
}
