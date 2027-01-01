import AppKit
import ImageIO
import PDFKit
import Vision

/// The helper program that reads PDFs, scans and pictures of text, one job per line of input.
/// Everything happens on this Mac: PDFKit takes stored text and Vision recognises the rest.
@main enum DocumentReader {
    static let mostPages = 5000
    static let longestPage = 200_000
    static let longestSide: CGFloat = 4000

    static func main() {
        // Reading must never download a file that is only in iCloud.
        _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        while let line = readLine() {
            autoreleasepool {
                guard let job = try? JSONDecoder().decode(PageJob.self, from: Data(line.utf8)) else {
                    return send(PageReply(end: .failed))
                }
                send(PageReply(end: read(job)))
            }
        }
    }

    static func send(_ reply: PageReply) {
        guard let line = try? JSONEncoder().encode(reply) else { return }
        FileHandle.standardOutput.write(line + Data("\n".utf8))
    }

    static func read(_ job: PageJob) -> PageReply.End {
        let url = URL(fileURLWithPath: job.path)
        return url.pathExtension.lowercased() == "pdf" ? pdf(url, job) : picture(url, job)
    }

    static func pdf(_ url: URL, _ job: PageJob) -> PageReply.End {
        guard let document = PDFDocument(url: url) else { return .failed }
        guard !document.isLocked else { return .locked }
        let count = min(document.pageCount, mostPages)
        guard count > 0 else { return .failed }
        var end = PageReply.End.read
        for number in stride(from: max(1, job.from), through: count, by: 1) {
            autoreleasepool {
                guard let page = document.page(at: number - 1) else { return }
                let text = page.string ?? ""
                // A few stray characters, such as a stamped page number, do not make a page readable.
                let readable = text.unicodeScalars.lazy.filter(CharacterSet.alphanumerics.contains).prefix(12).count == 12
                if !job.scan {
                    if !readable { end = .scan }
                    if !text.isEmpty { send(PageReply(page: number, text: String(text.unicodeScalars.prefix(longestPage)))) }
                } else if !readable {
                    send(PageReply(page: number))
                    guard let image = draw(page), let seen = recognise(image) else {
                        end = .failed
                        return
                    }
                    // Keep what the page said itself, such as a number stamped on the scan.
                    send(PageReply(page: number, text: seen.isEmpty ? text : text.isEmpty ? seen : text + "\n" + seen))
                }
            }
        }
        return end
    }

    static func draw(_ page: PDFPage) -> CGImage? {
        var size = page.bounds(for: .cropBox).size
        if page.rotation % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
        guard size.width > 0, size.height > 0 else { return nil }
        // 200 dots per inch reads small print well.
        let scale = min(200 / 72, longestSide / max(size.width, size.height))
        let image = page.thumbnail(of: CGSize(width: size.width * scale, height: size.height * scale), for: .cropBox)
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    static func picture(_ url: URL, _ job: PageJob) -> PageReply.End {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return .failed }
        // Scanners save several pages in one TIFF. Other formats keep previews there.
        let pages = url.pathExtension.lowercased().hasPrefix("tif") ? min(CGImageSourceGetCount(source), mostPages) : 1
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(longestSide),
        ]
        var failed = false
        for number in stride(from: max(1, job.from), through: pages, by: 1) {
            autoreleasepool {
                send(PageReply(page: number))
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, number - 1, options as CFDictionary), let text = recognise(image) else {
                    failed = true
                    return
                }
                send(PageReply(page: number, text: text))
            }
        }
        return failed || pages == 0 ? .failed : .read
    }

    /// nil when recognition itself fails, as opposed to finding nothing.
    static func recognise(_ image: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return nil }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first }.filter { $0.confidence >= 0.3 }
        return String(lines.map(\.string).joined(separator: "\n").unicodeScalars.prefix(longestPage))
    }
}
