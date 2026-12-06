import Foundation
import XCTest
@testable import YuTingCore

final class HTTPProtocolPBTTests: XCTestCase {
    func testIncrementalHeaderScannerMatchesSinglePass() {
        PBT.check(
            "IncrementalHeaderScannerEqualsFullScan",
            iterations: 400,
            edgeCases: [
                ("GET /api/books HTTP/1.1\r\nHost: localhost\r\n\r\nTRAILING", [1, 2, 3]),
                ("HEAD /books/a/b.m4a HTTP/1.1\r\n\r\n", [5, 4, 100])
            ],
            generator: { rng in
                let len = rng.nextInt(in: 20...300)
                let body = PBT.randomString(&rng, maxLen: len, alphabet: Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/: -_"))
                let req = "GET /\(body) HTTP/1.1\r\nHost: localhost\r\n\r\nREST"
                let splits = (0..<8).map { _ in rng.nextInt(in: 1...16) }
                return (req, splits)
            }
        ) { input in
            let full = Data(input.0.utf8)
            var scanner = HTTPHeaderScanner(maxHeaderBytes: 64 * 1024)
            var buf = Data()
            var offset = 0
            var chunkIdx = 0
            var foundOffset: Int?

            while offset < full.count {
                let step = input.1[chunkIdx % input.1.count]
                chunkIdx += 1
                let end = min(full.count, offset + step)
                buf.append(full[offset..<end])
                offset = end
                switch scanner.scan(buffer: buf) {
                case .found(let headerEnd):
                    foundOffset = headerEnd
                case .incomplete:
                    break
                case .headerTooLarge:
                    return false
                }
                if foundOffset != nil { break }
            }

            let expected = full.range(of: HTTPHeaderScanner.delimiter)?.upperBound
            return foundOffset == expected
        }
    }

    func testByteRangeParserInvariants() {
        let edges: [(String?, Int64)] = [
            (nil, 1000),
            ("bytes=0-0", 1),
            ("bytes=0-999999", 500),
            ("bytes= 10 - 20 ", 100),
            ("bytes=-10", 5),
            ("bytes=100-50", 200),
            ("bytes=0-10, 20-30", 100),
            ("bytes=100-200", 100),
            ("bytes=0-0", 0)
        ]
        PBT.check(
            "ByteRangeBoundsAndRFC9110Invariants",
            iterations: 800,
            edgeCases: edges,
            generator: { rng in
                let size = Int64(rng.nextInt(in: 0...10_000))
                let kind = rng.nextInt(in: 0...6)
                switch kind {
                case 0:
                    let a = rng.nextInt(in: -10...12_000)
                    let b = rng.nextInt(in: -10...12_000)
                    return ("bytes=\(a)-\(b)", size)
                case 1:
                    let a = rng.nextInt(in: 0...12_000)
                    return ("bytes=\(a)-", size)
                case 2:
                    let n = rng.nextInt(in: -5...12_000)
                    return ("bytes=-\(n)", size)
                case 3:
                    return ("bytes= 0 - 10 , 20 - 30 ", size)
                case 4:
                    return ("bytes=  \(rng.nextInt(in: 0...100)) - \(rng.nextInt(in: 0...200))  ", size)
                case 5:
                    return ("items=0-5", size)
                default:
                    return (nil, size)
                }
            }
        ) { header, fileSize in
            let res = HTTPByteRangeParser.parse(header: header, fileSize: fileSize)
            switch res {
            case .none:
                return header == nil || !header!.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("bytes=")
            case .single(let start, let end):
                return fileSize > 0 && start >= 0 && start <= end && end < fileSize
            case .multiple:
                return fileSize > 0 && (header?.contains(",") == true)
            case .unsatisfiable:
                return true
            }
        }

        // 特定回归断言：空格 range 与多段 range
        XCTAssertEqual(HTTPByteRangeParser.parse(header: "bytes= 0 - 10", fileSize: 100), .single(start: 0, end: 10))
        XCTAssertEqual(HTTPByteRangeParser.parse(header: "bytes=0-10, 20-30", fileSize: 100), .multiple)
        // 弱 ETag 兼容
        XCTAssertEqual(HTTPByteRangeParser.extractETagToken("W/\"etag-123\""), "etag-123")
        XCTAssertFalse(HTTPByteRangeParser.matchesIfRange("W/\"etag-123\"", currentStrongETag: "\"etag-123\""))
        XCTAssertTrue(HTTPByteRangeParser.matchesIfRange("\"etag-123\"", currentStrongETag: "\"etag-123\""))
    }

    func testHeadResponseNeverHasBody() {
        PBT.check(
            "HeadResponseAlwaysEmptyBody",
            iterations: 300,
            generator: { rng in
                let len = rng.nextInt(in: 0...512)
                return Data((0..<len).map { _ in UInt8.random(in: 0...255) })
            }
        ) { payload in
            HTTPResponseHeadGuard.bodyToSend(isHead: true, body: payload).isEmpty
                && HTTPResponseHeadGuard.bodyToSend(isHead: false, body: payload) == payload
        }
    }
}
