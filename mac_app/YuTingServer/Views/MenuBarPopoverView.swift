import AppKit
import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var store: AppStore
    @Environment(\.openWindow) private var openWindow
    @State private var copiedFeedback = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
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
                Button(store.isServerRunning ? "停止" : "启动") {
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
                    Button {
                        store.copyToPasteboard(store.primaryConnectURL)
                        copiedFeedback = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedFeedback = false
                        }
                    } label: {
                        Label(copiedFeedback ? "已复制" : "复制", systemImage: copiedFeedback ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Text("共 \(store.books.count) 本书 · 可同步 \(store.books.reduce(0) { $0 + $1.dto.readyChapters }) 章节")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let prog = store.taskProgress {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("\(prog.taskKind.rawValue)：\(prog.chapterId.isEmpty ? prog.bookId : prog.chapterId)")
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

    private var statusColor: Color {
        switch store.serverState {
        case .running: return .green
        case .starting: return .orange
        case .failed: return .red
        case .stopped: return .gray
        }
    }

    private var statusSubtitle: String {
        switch store.serverState {
        case .running(let port):
            return "运行中 · 端口 \(port)"
        case .starting:
            return "正在启动..."
        case .failed(let msg):
            return msg
        case .stopped:
            return "已停止"
        }
    }
}
