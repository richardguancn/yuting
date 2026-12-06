import Foundation

/// 通用后台防抖原子 JSON 文件持久化工具：
/// 消除 `HighlightStore` / `ReadingStatsStore` / `VocabularyStore` 三处重复样板，
/// 并将磁盘编码与 `.atomic` 写入从 `@MainActor` 移到串行后台队列。
public final class JSONFileStore<Payload: Codable & Sendable>: @unchecked Sendable {
    public let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let queue: DispatchQueue
    private var pendingWorkItem: DispatchWorkItem?
    private var latestSnapshot: Payload?
    private let debounceSeconds: TimeInterval

    public init(
        folderName: String = "YuTingData",
        fileName: String,
        prettyPrinted: Bool = false,
        debounceSeconds: TimeInterval = 0.25,
        baseDirectory: URL? = nil
    ) {
        let fm = FileManager.default
        let docs = baseDirectory ?? fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent(folderName, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent(fileName)

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if prettyPrinted {
            enc.outputFormatting = [.prettyPrinted]
        }
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        self.debounceSeconds = debounceSeconds
        self.queue = DispatchQueue(label: "com.gdy.yuting.jsonstore.\(fileName)", qos: .utility)
    }

    public func loadSync() -> Payload? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? decoder.decode(Payload.self, from: data)
    }

    /// 异步防抖入队写入（不阻塞主线程）。
    public func scheduleSave(_ payload: Payload) {
        queue.async { [weak self] in
            guard let self else { return }
            self.latestSnapshot = payload
            self.pendingWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.writeLatestSyncOnQueue()
            }
            self.pendingWorkItem = item
            self.queue.asyncAfter(deadline: .now() + self.debounceSeconds, execute: item)
        }
    }

    /// 立即同步落盘（用于 App 退后台/关闭前刷新）。
    public func flushSync(_ payload: Payload? = nil) {
        queue.sync {
            if let payload {
                self.latestSnapshot = payload
            }
            self.pendingWorkItem?.cancel()
            self.pendingWorkItem = nil
            self.writeLatestSyncOnQueue()
        }
    }

    private func writeLatestSyncOnQueue() {
        guard let snapshot = latestSnapshot,
              let data = try? encoder.encode(snapshot) else {
            return
        }
        try? data.write(to: fileURL, options: .atomic)
    }
}
