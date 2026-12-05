import AppKit
import SwiftUI

struct ServerDashboardView: View {
    @ObservedObject var store: AppStore
    @State private var portInput: String = ""
    @State private var copiedAddress: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                statusCard
                addressCard
                quickConfigCard
                requestLogCard
            }
            .padding(20)
        }
        .navigationTitle("局域网服务")
        .onAppear {
            portInput = String(store.config.port)
        }
        .onChange(of: store.config.port) { _, newValue in
            portInput = String(newValue)
        }
    }

    private var statusCard: some View {
        GroupBox {
            HStack(spacing: 16) {
                ZStack {
                    Circle()
                        .fill(statusColor.opacity(0.15))
                        .frame(width: 48, height: 48)
                    Image(systemName: store.isServerRunning ? "dot.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                        .font(.title2)
                        .foregroundStyle(statusColor)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(statusTitle)
                        .font(.title3.weight(.semibold))
                    Text(statusDetail)
                        .font(.callout)
                        .foregroundStyle(isFailedState ? .red : .secondary)
                }

                Spacer()

                HStack(spacing: 10) {
                    if store.isServerRunning {
                        Button("重启服务") {
                            store.restartServer()
                        }
                        .buttonStyle(.bordered)
                        Button("停止服务") {
                            store.stopServer()
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button("启动服务") {
                            store.startServer()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BrandPalette.clownfishOrange)
                    }
                }
            }
            .padding(6)
        }
    }

    private var addressCard: some View {
        GroupBox("手机连接地址（iOS 鱼听 App 填入以下地址）") {
            VStack(alignment: .leading, spacing: 10) {
                addressRow(
                    title: "手机推荐连接",
                    subtitle: store.lanAddresses.first.map { "物理网卡 \($0.interface)" } ?? "未检测到局域网网卡",
                    url: store.primaryConnectURL,
                    highlighted: true
                )

                Divider()

                addressRow(
                    title: "本机回环地址",
                    subtitle: "本机调试 / 浏览器校验",
                    url: store.localConnectURL,
                    highlighted: false
                )

                if store.lanAddresses.count > 1 {
                    Divider()
                    ForEach(store.lanAddresses.dropFirst()) { item in
                        addressRow(
                            title: "备用网卡 \(item.interface)",
                            subtitle: "局域网备用地址",
                            url: "http://\(item.ip):\(store.effectivePort)",
                            highlighted: false
                        )
                    }
                }
            }
            .padding(6)
        }
    }

    private func addressRow(title: String, subtitle: String, url: String, highlighted: Bool) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(url)
                .font(.system(.body, design: .monospaced).weight(highlighted ? .semibold : .regular))
                .foregroundStyle(highlighted ? BrandPalette.clownfishOrange : .primary)
                .textSelection(.enabled)

            Button {
                store.copyToPasteboard(url)
                copiedAddress = url
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if copiedAddress == url {
                        copiedAddress = nil
                    }
                }
            } label: {
                Label(copiedAddress == url ? "已复制" : "复制", systemImage: copiedAddress == url ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var quickConfigCard: some View {
        GroupBox("服务配置与书库目录") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Text("书库目录")
                        .frame(width: 80, alignment: .leading)
                    Text(store.config.audiobooksDir)
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button("更改...") {
                        pickAudiobooksDirectory()
                    }
                    .buttonStyle(.bordered)
                    Button("在 Finder 打开") {
                        store.openAudiobooksInFinder()
                    }
                    .buttonStyle(.bordered)
                }

                Divider()

                HStack(spacing: 12) {
                    Text("监听端口")
                        .frame(width: 80, alignment: .leading)
                    TextField("8765", text: $portInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .onSubmit { applyPortChange() }

                    Button("应用并重启") {
                        applyPortChange()
                    }
                    .buttonStyle(.bordered)
                    .disabled(Int(portInput) == nil || Int(portInput) == store.config.port)

                    Spacer()

                    Toggle("启动时自动开启服务", isOn: $store.config.autoStartServer)
                        .toggleStyle(.checkbox)

                    Toggle(
                        "登录时自动启动",
                        isOn: Binding(
                            get: { store.launchAtLoginEnabled },
                            set: { store.setLaunchAtLogin($0) }
                        )
                    )
                    .toggleStyle(.checkbox)
                }

                if let msg = store.launchAtLoginMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding(6)
        }
    }

    private var requestLogCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("实时同步请求日志")
                        .font(.headline)
                    Text("共 \(store.requestLogs.count) 条")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("刷新书库") {
                        store.reloadBooks()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("清空日志") {
                        store.clearRequestLogs()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.requestLogs.isEmpty)
                }

                if store.requestLogs.isEmpty {
                    HStack {
                        Spacer()
                        VStack(spacing: 6) {
                            Image(systemName: "waveform.path.ecg")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text("暂无连接记录，手机鱼听 App 同步时会在此显示实时请求。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 24)
                        Spacer()
                    }
                } else {
                    VStack(spacing: 0) {
                        ForEach(store.requestLogs.prefix(50)) { entry in
                            HStack(spacing: 10) {
                                Text(Formatters.timestamp(entry.timestamp))
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 64, alignment: .leading)

                                Text("\(entry.statusCode)")
                                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(entry.statusCode < 400 ? Color.green : Color.red)
                                    .frame(width: 34, alignment: .leading)

                                Text(entry.method)
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(width: 42, alignment: .leading)

                                Text(entry.clientIP)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(BrandPalette.oceanTeal)
                                    .frame(width: 112, alignment: .leading)

                                Text(entry.path)
                                    .font(.system(.caption, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                Spacer()

                                if entry.responseBytes > 0 {
                                    Text(Formatters.fileSizeSummary(bytes: entry.responseBytes))
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 5)
                            .padding(.horizontal, 6)
                            Divider()
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    private func applyPortChange() {
        guard let p = Int(portInput), p > 0 && p <= 65535 else {
            portInput = String(store.config.port)
            return
        }
        store.config.port = p
        store.restartServer()
    }

    private func pickAudiobooksDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择有声书书库目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: store.config.audiobooksDir)
        if panel.runModal() == .OK, let url = panel.url {
            store.config.audiobooksDir = url.path
            store.restartServer()
        }
    }

    private var statusColor: Color {
        switch store.serverState {
        case .running: return .green
        case .starting: return .orange
        case .failed: return .red
        case .stopped: return .gray
        }
    }

    private var isFailedState: Bool {
        if case .failed = store.serverState { return true }
        return false
    }

    private var statusTitle: String {
        switch store.serverState {
        case .running(let port): return "鱼听局域网书库服务运行中（端口 \(port)）"
        case .starting: return "正在启动局域网书库服务..."
        case .failed: return "局域网服务启动受阻"
        case .stopped: return "局域网书库服务已停止"
        }
    }

    private var statusDetail: String {
        switch store.serverState {
        case .running:
            return "共发现 \(store.books.count) 本有声书，支持 Range 断点续传与 iOS 增量离线同步。"
        case .starting:
            return "正在绑定本地 TCP 端口并扫描书库..."
        case .failed(let msg):
            return msg
        case .stopped:
            return "点击右侧「启动服务」即可恢复 iOS 端同步。"
        }
    }
}
