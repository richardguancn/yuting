import Foundation
import XCTest
@testable import YuTingCore

private struct BenchHighlight: IndexedHighlight {
    let id: UUID
    let bookId: String
    let chapterId: String
    let paragraphId: String
    let charStart: Int
    let charEnd: Int
    let createdAt: Date
}

private struct LegacyAlignmentDoc: Decodable {
    struct Sentence: Decodable {
        let id: String
        let displayText: String
        let spokenText: String
        let startMs: Int
        let endMs: Int
        enum CodingKeys: String, CodingKey {
            case id, displayText = "display_text", spokenText = "spoken_text", startMs = "start_ms", endMs = "end_ms"
        }
    }
    struct Paragraph: Decodable {
        let id: String
        let sentences: [Sentence]
    }
    let chapterId: String
    let paragraphs: [Paragraph]
    enum CodingKeys: String, CodingKey {
        case chapterId = "chapter_id", paragraphs
    }
}

final class PerformanceBenchmarkTests: XCTestCase {
    private func measureMs(_ iterations: Int = 1, _ block: () -> Void) -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations {
            block()
        }
        return (CFAbsoluteTimeGetCurrent() - start) * 1000.0
    }

    func testRunAllBenchmarksAndPrintSpeedups() throws {
        var reportLines: [String] = ["=== YuTing Core 实测性能基准对比 ==="]

        // 1. Highlight 渲染查询（200 段 x 1,000 条划线）
        let highlights: [BenchHighlight] = (0..<1000).map { i in
            BenchHighlight(
                id: UUID(),
                bookId: "book_\(i % 5)",
                chapterId: "ch_\(i % 10)",
                paragraphId: "p_\(i % 200)",
                charStart: i % 30,
                charEnd: (i % 30) + 5,
                createdAt: Date()
            )
        }
        let hlIndex = HighlightLookupIndex(items: highlights)
        let legacyHLMs = measureMs(200) {
            for p in 0..<200 {
                let _ = highlights
                    .filter { $0.bookId == "book_0" && $0.chapterId == "ch_0" && $0.paragraphId == "p_\(p)" }
                    .sorted { $0.charStart < $1.charStart }
            }
        }
        let optHLMs = measureMs(200) {
            for p in 0..<200 {
                let _ = hlIndex.query(bookId: "book_0", chapterId: "ch_0", paragraphId: "p_\(p)")
            }
        }
        reportLines.append(String(format: "1. Highlight 200段x1000条查询(x200): Legacy=%.2f ms | Optimized=%.2f ms | Speedup=%.1fx",
                                  legacyHLMs, optHLMs, legacyHLMs / max(0.001, optHLMs)))

        // 2. 全书全文搜索（优先加载真实工作区 audiobooks/，若不可用则回退合成 200 章）
        let realAudiobooks = URL(fileURLWithPath: "/Users/gdy/Documents/我的/书/audiobooks", isDirectory: true)
        var chapterSources: [BookChapterSource] = []
        if let bookDirs = try? FileManager.default.contentsOfDirectory(at: realAudiobooks, includingPropertiesForKeys: nil) {
            for dir in bookDirs {
                let alignDir = dir.appendingPathComponent("alignments", isDirectory: true)
                if let files = try? FileManager.default.contentsOfDirectory(at: alignDir, includingPropertiesForKeys: nil) {
                    for f in files where f.pathExtension == "json" {
                        chapterSources.append(BookChapterSource(
                            bookId: dir.lastPathComponent,
                            bookTitle: dir.lastPathComponent,
                            chapterId: f.deletingPathExtension().lastPathComponent,
                            chapterTitle: f.deletingPathExtension().lastPathComponent,
                            chapterIndex: chapterSources.count,
                            alignmentURL: f
                        ))
                    }
                }
            }
        }

        if !chapterSources.isEmpty {
            let searchIndex = BookSearchIndex()
            let indexBuildMs = measureMs(1) {
                searchIndex.sync(chapters: chapterSources)
            }
            let queries = ["人生", "社会", "思考", "时间", "自己"]
            let legacySearchMs = measureMs(1) {
                for q in queries {
                    var count = 0
                    for ch in chapterSources {
                        guard let data = try? Data(contentsOf: ch.alignmentURL),
                              let doc = try? JSONDecoder().decode(LegacyAlignmentDoc.self, from: data) else { continue }
                        for p in doc.paragraphs {
                            for s in p.sentences where s.displayText.localizedCaseInsensitiveContains(q) {
                                count += 1
                                if count >= 80 { break }
                            }
                            if count >= 80 { break }
                        }
                        if count >= 80 { break }
                    }
                }
            }
            let optSearchMs = measureMs(1) {
                for q in queries {
                    let _ = searchIndex.search(query: q, maxResults: 80)
                }
            }
            reportLines.append(String(format: "2. 真实书库(%d章)5次全文搜索: Legacy=%.2f ms | IndexBuild=%.2f ms | OptimizedQuery=%.2f ms | QuerySpeedup=%.1fx",
                                      chapterSources.count, legacySearchMs, indexBuildMs, optSearchMs, legacySearchMs / max(0.001, optSearchMs)))
        }

        // 3. Mac 书库扫描缓存命中（真实 audiobooks/）
        if FileManager.default.fileExists(atPath: realAudiobooks.path) {
            let dirs = (try? FileManager.default.contentsOfDirectory(at: realAudiobooks, includingPropertiesForKeys: nil)) ?? []
            let bookDirs = dirs.filter {
                FileManager.default.fileExists(atPath: $0.appendingPathComponent("book.json").path)
            }
            var cachedFingerprints: [String: BookDirectoryFingerprint] = [:]
            for d in bookDirs {
                if let fp = BookDirectoryFingerprint.compute(for: d) {
                    cachedFingerprints[d.path] = fp
                }
            }
            let legacyScanMs = measureMs(20) {
                for d in bookDirs {
                    let manifestURL = d.appendingPathComponent("book.json")
                    if let data = try? Data(contentsOf: manifestURL),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let chs = obj["chapters"] as? [[String: Any]] {
                        let _ = chs.compactMap { $0["audio_file"] as? String }.map {
                            BookScannerCore.fileVersion(at: d.appendingPathComponent($0))
                        }
                        let _ = try? NSRegularExpression(pattern: #"^[\[\(（【][^\]\)）】]{1,8}[\]\)）】]\s*"#)
                    }
                }
            }
            let optScanMs = measureMs(20) {
                for d in bookDirs {
                    if let fp = BookDirectoryFingerprint.compute(for: d),
                       cachedFingerprints[d.path] == fp {
                        continue
                    }
                }
            }
            reportLines.append(String(format: "3. 真实书库(%d本)扫盘x20: Legacy=%.2f ms | CachedHit=%.2f ms | Speedup=%.1fx",
                                      bookDirs.count, legacyScanMs, optScanMs, legacyScanMs / max(0.001, optScanMs)))
        }

        // 4. Pipeline 10,000 行单 chunk 切分：Legacy O(M^2) vs LineChunkSplitter O(N)
        let bigLogText = (0..<10_000).map { "[\($0 % 20)] \($0)/10000 (50%) - 正在合成长段落日志性能对比测试文本内容" }.joined(separator: "\n") + "\n"
        let bigLogData = Data(bigLogText.utf8)
        let legacyLogMs = measureMs(1) {
            var buf = bigLogData
            var out: [String] = []
            while let idx = buf.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let slice = buf[..<idx]
                if !slice.isEmpty, let s = String(data: slice, encoding: .utf8) {
                    out.append(s)
                }
                buf.removeSubrange(0...idx)
            }
            XCTAssertEqual(out.count, 10_000)
        }
        let optLogMs = measureMs(1) {
            var splitter = LineChunkSplitter()
            let out = splitter.append(bigLogData)
            XCTAssertEqual(out.count, 10_000)
        }
        reportLines.append(String(format: "4. Pipeline 10000行Chunk切分: Legacy=%.2f ms | Optimized=%.2f ms | Speedup=%.1fx",
                                  legacyLogMs, optLogMs, legacyLogMs / max(0.001, optLogMs)))

        // 5. HTTP 32KB 慢速分片 Header 扫描：Legacy O(N^2) vs HTTPHeaderScanner O(N)
        let hugeHeader = Data(("GET /books/book/ch01.m4a HTTP/1.1\r\n" + String(repeating: "X-Pad: 0123456789abcdef\r\n", count: 1200) + "\r\n").utf8)
        let delim = Data("\r\n\r\n".utf8)
        let legacyHeaderMs = measureMs(1) {
            var buf = Data()
            var pos = 0
            while pos < hugeHeader.count {
                let end = min(hugeHeader.count, pos + 64)
                buf.append(hugeHeader[pos..<end])
                pos = end
                if buf.range(of: delim) != nil { break }
            }
        }
        let optHeaderMs = measureMs(1) {
            var scanner = HTTPHeaderScanner(maxHeaderBytes: 64 * 1024)
            var buf = Data()
            var pos = 0
            while pos < hugeHeader.count {
                let end = min(hugeHeader.count, pos + 64)
                buf.append(hugeHeader[pos..<end])
                pos = end
                if case .found = scanner.scan(buffer: buf) { break }
            }
        }
        reportLines.append(String(format: "5. HTTP %dB 慢速分片Header扫描: Legacy=%.2f ms | Optimized=%.2f ms | Speedup=%.1fx",
                                  hugeHeader.count, legacyHeaderMs, optHeaderMs, legacyHeaderMs / max(0.001, optHeaderMs)))

        // 6. 拼音 500 字折行布局（x500）
        let units = (0..<500).map { i in
            PinyinBreakableUnit(width: i % 7 == 0 ? 14 : 26, isNoLineStart: i % 15 == 14)
        }
        let optLayoutMs = measureMs(500) {
            let _ = PinyinLineBreaker.layout(units: units, maxWidth: 340, firstLineIndent: 28, itemSpacing: 2)
        }
        reportLines.append(String(format: "6. 拼音500字折行x500: Optimized=%.2f ms (%.3f ms/次)",
                                  optLayoutMs, optLayoutMs / 500.0))

        let joined = reportLines.joined(separator: "\n")
        print("\n\(joined)\n")
        XCTAssertGreaterThan(legacyHLMs / max(0.001, optHLMs), 10.0)
        XCTAssertGreaterThan(legacyLogMs / max(0.001, optLogMs), 5.0)
    }
}
