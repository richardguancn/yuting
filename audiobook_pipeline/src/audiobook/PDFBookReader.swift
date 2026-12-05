import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

enum PDFBookReader {
    static let argument = "--yuting-read-pdf"
    static let svgArgument = "--yuting-rasterize-svg"

    private struct Page: Encodable {
        let text: String
        let filename: String
    }

    private struct Bookmark: Encodable {
        let page: Int
        let title: String
    }

    private struct Book: Encodable {
        let title: String?
        let author: String?
        let bookmarks: [Bookmark]
        let pages: [Page]
    }

    private struct ImportError: LocalizedError {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    static func run(_ arguments: [String]) -> Int32 {
        do {
            guard arguments.count == 2 else { throw ImportError("缺少 PDF 路径或输出目录。") }
            let source = URL(fileURLWithPath: arguments[0])
            let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
            try extract(source: source, output: output)
            return 0
        } catch {
            report(error.localizedDescription)
            return 1
        }
    }

    static func rasterizeSVG(_ arguments: [String]) -> Int32 {
        guard arguments.count == 2,
              let source = NSImage(contentsOfFile: arguments[0]),
              source.size.width.isFinite, source.size.height.isFinite,
              min(source.size.width, source.size.height) > 0 else { return 1 }
        let scale = min(3, 2200 / max(source.size.width, source.size.height))
        let width = max(1, Int((source.size.width * scale).rounded()))
        let height = max(1, Int((source.size.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 1 }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        source.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        let url = URL(fileURLWithPath: arguments[1])
        guard let image = context.makeImage(),
              let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return 1 }
        CGImageDestinationAddImage(writer, image, nil)
        return CGImageDestinationFinalize(writer) ? 0 : 1
    }

    private static func extract(source: URL, output: URL) throws {
        guard let document = PDFDocument(url: source) else { throw ImportError("无法读取 PDF，文件可能已损坏。") }
        guard !document.isLocked, document.allowsCopying else { throw ImportError("PDF 有密码或禁止复制。请先使用可读取的副本。") }
        guard document.pageCount > 0 else { throw ImportError("PDF 中没有可导入的页面。") }

        let outline = document.outlineRoot
        let bookmarks = (0..<(outline?.numberOfChildren ?? 0)).compactMap { index -> Bookmark? in
            guard let item = outline?.child(at: index),
                  let page = (item.destination ?? (item.action as? PDFActionGoTo)?.destination)?.page,
                  let title = item.label?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
            let pageIndex = document.index(for: page)
            guard (0..<document.pageCount).contains(pageIndex) else { return nil }
            return Bookmark(page: pageIndex + 1, title: title)
        }
        var pages: [Page] = []
        var ocrCount = 0
        var unreadable: [Int] = []
        for index in 0..<document.pageCount {
            let page = try autoreleasepool { () throws -> Page in
                let number = index + 1
                guard let pdfPage = document.page(at: index), let raster = render(pdfPage) else {
                    throw ImportError("无法保留 PDF 第 \(number) 页的原图。")
                }
                let filename = "page-\(number).jpg"
                try saveJPEG(raster, at: output.appendingPathComponent(filename))

                var text = pdfPage.string ?? ""
                let embeddedCount = readableCount(text)
                if embeddedCount < 24 {
                    ocrCount += 1
                    do {
                        let recognized = try recognize(raster)
                        if readableCount(recognized) > embeddedCount { text = recognized }
                    } catch {
                        report("第 \(number) 页文字识别失败，已保留原图：\(error.localizedDescription)")
                    }
                }
                if readableCount(text) == 0 { unreadable.append(number) }
                if number == 1 || number % 5 == 0 || number == document.pageCount {
                    report("正在导入 PDF \(number)/\(document.pageCount) 页，已尝试识别 \(ocrCount) 页。")
                }
                return Page(text: text, filename: filename)
            }
            pages.append(page)
        }
        if !unreadable.isEmpty {
            let examples = unreadable.prefix(10).map(String.init).joined(separator: "、")
            report("\(unreadable.count) 页没有可朗读文字，已保留原图（例如第 \(examples) 页）。")
        }
        let attributes = document.documentAttributes
        let book = Book(title: attributes?[PDFDocumentAttribute.titleAttribute] as? String,
                        author: attributes?[PDFDocumentAttribute.authorAttribute] as? String,
                        bookmarks: bookmarks, pages: pages)
        try JSONEncoder().encode(book).write(to: output.appendingPathComponent("pages.json"), options: .atomic)
    }

    private static func render(_ page: PDFPage) -> CGImage? {
        guard let reference = page.pageRef else { return nil }
        let box = page.bounds(for: .cropBox)
        guard box.width.isFinite, box.height.isFinite, min(box.width, box.height) > 0 else { return nil }
        let scale = min(3, 2200 / max(box.width, box.height))
        let width = max(1, Int((box.width * scale).rounded()))
        let height = max(1, Int((box.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(rect)
        // PDF 绘制变换按页面点数计算，像素放大由位图上下文负责。
        context.scaleBy(x: CGFloat(width) / box.width, y: CGFloat(height) / box.height)
        let pageRect = CGRect(origin: .zero, size: box.size)
        context.concatenate(reference.getDrawingTransform(.cropBox, rect: pageRect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(reference)
        return context.makeImage()
    }

    private static func saveJPEG(_ image: CGImage, at url: URL) throws {
        guard let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ImportError("无法建立 PDF 原图文件。")
        }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.83] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw ImportError("无法保存 PDF 原图。") }
    }

    private static func recognize(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let available = try request.supportedRecognitionLanguages()
        let languages = ["zh-Hans", "zh-Hant", "en-US"].filter(available.contains)
        if !languages.isEmpty { request.recognitionLanguages = languages }
        try VNImageRequestHandler(cgImage: image).perform([request])
        let lines = request.results ?? []
        var text = ""
        var previous: CGRect?
        for line in lines {
            guard let content = line.topCandidates(1).first?.string else { continue }
            if let previous {
                let current = line.boundingBox
                let paragraphBreak = previous.minY - current.maxY > max(previous.height, current.height) * 0.7
                    || current.midY > previous.midY + max(previous.height, current.height)
                text += paragraphBreak ? "\n\n" : "\n"
            }
            text += content
            previous = line.boundingBox
        }
        return text
    }

    private static func readableCount(_ text: String) -> Int {
        text.unicodeScalars.lazy.filter { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }.count
    }

    private static func report(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
