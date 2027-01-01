import AppKit
import CoreText
import Foundation
import PDFKit

/// Reads generated PDFs and pictures with the built `DocumentReader`, whose path is the first argument.
/// With the path of a built `fsearch` as the second, also searches them through the real engine.
@main enum DocumentTests {
    struct Failed: Error { let label: String }
    /// Switched by the tests, read by the library.
    final class Switch: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        var on: Bool { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    static func main() async throws {
        let arguments = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        guard let helper = arguments.first else { throw Failed(label: "give the path of DocumentReader") }
        var checks = 0
        func check(_ success: Bool, _ label: String) throws {
            guard success else { throw Failed(label: label) }
            checks += 1
        }

        let tmp = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        // Short, because the engine's socket path must be.
        let home = tmp.appendingPathComponent("h"), docs = home.appendingPathComponent("Documents")
        for folder in ["Documents", "Work", ".hidden", "Work/Tool.app", "Documents/private", "Library/Application Support/FSearch", "Library/Caches"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try "# mine\n~/Documents/private/\n".write(to: home.appendingPathComponent("Library/Application Support/FSearch/content-skip.txt"), atomically: false, encoding: .utf8)

        // Which files are read.
        let scope = DocumentScope(home: home.path)
        func reads(_ path: String) -> Bool { scope.reads(home.path + "/" + path) }
        try check(reads("Documents/a.pdf") && reads("Work/a.PDF") && reads("Documents/scan.JPG"), "documents are read")
        try check(!reads("Work/photo.jpg") && !reads(".hidden/a.pdf") && !reads("Work/Tool.app/a.pdf") && !reads("Library/Caches/a.pdf"), "other files are not")
        try check(reads("Library/Mobile Documents/com~apple~CloudDocs/a.pdf") && !scope.reads("/Library/a.pdf"), "iCloud Drive, and only this home")
        try check(!reads("Documents/private/a.pdf") && reads("Documents/private2.pdf"), "folders the user skips")

        // How text is kept and looked for.
        try check(DocumentStore.tidy("the termi-\nnation  of\u{00A0}o\u{FB03}ce\nUse") == "the termination of office Use", "tidied text")
        try check(DocumentStore.expression(#"say "hi" no"#) == #""say ""hi"" no"*"#, "quoted expression")
        try check(DocumentStore.expression("- a") == nil, "too little to look for")

        try check(DocumentStore.expression("東京都庁") == #""東 京 都 庁"*"#, "characters without spaces")
        let long = String(repeating: "filler words ", count: 40) + "the Café-Break, clause of 東京都庁 ends " + String(repeating: "more words ", count: 40)
        let extract = DocumentStore.extract(DocumentStore.spaced(long), "cafe break clau")
        try check(extract.contains("Café-Break, clause of 東京都庁 ends") && extract.hasPrefix("…") && extract.hasSuffix("…") && extract.count < 240, "extract around a match")
        let apart = DocumentStore.extract("It falls apart. " + String(repeating: "filler ", count: 50) + "Each has a part to play.", "a part")
        try check(apart.contains("has a part to play"), "extract at the words, not inside another")

        // A scan stopped part way carries on after the last page kept, and an index in use by another copy is left alone.
        do {
            let file = tmp.appendingPathComponent("part/documents.sqlite"), store = try DocumentStore(file)
            try Data("x".utf8).write(to: docs.appendingPathComponent("part.pdf"))
            let listed = [FileHit(path: docs.appendingPathComponent("part.pdf").path, isFolder: false, size: 1, modified: .now)]
            let (first, second) = (try await store.sync(listed, scope: scope), try await store.sync(listed, scope: scope))
            try check(first && !second, "a change is noticed once")
            guard let item = try await store.next(.text) else { throw Failed(label: "waiting document") }
            try await store.finish(item, .scan)
            try await store.add(.init(number: 1, text: "page one"), to: item)
            try check(try await store.next(.scan)?.next == 2, "carries on after page one")
            let other = try Database(file.path)
            try other.run("BEGIN IMMEDIATE")
            let again = try DocumentStore(file)
            try check(try await again.matches("\"page one\"*", limit: 10).found.count == 1, "opens while another copy writes")
            try other.run("ROLLBACK")
            // No longer listed, as when a picture is cropped until it is tiny.
            try Data("xy".utf8).write(to: docs.appendingPathComponent("part.pdf"))
            _ = try await store.sync([], scope: scope)
            try check(try await store.matches("\"page one\"*", limit: 10).found.isEmpty, "old text goes when an unlisted file changes")
            try FileManager.default.removeItem(at: docs.appendingPathComponent("part.pdf"))
        }

        // Documents to read.
        try pdf(docs.appendingPathComponent("lease.pdf"), ["Studio lease between the parties.", "The break clause applies after twelve months."])
        try pdf(docs.appendingPathComponent("scan.pdf"), ["Landlord consent is required for alterations."], scanned: true)
        try pdf(docs.appendingPathComponent("turned.pdf"), ["Insurance renewal falls on the ninth of October."], scanned: true, turned: true)
        try pdf(docs.appendingPathComponent("mixed.pdf"), ["Covering letter for the enclosed survey.", "Damp was found beneath the kitchen window."], scannedFrom: 1)
        try pdf(docs.appendingPathComponent("locked.pdf"), ["Secret words"], password: "sesame")
        try Data("%PDF-1.7 nonsense".utf8).write(to: docs.appendingPathComponent("broken.pdf"))
        try pdf(docs.appendingPathComponent("private/diary.pdf"), ["The break clause in my diary."])
        try pdf(home.appendingPathComponent("Work/rates (draft) [2].pdf"), ["The break clause was struck out of this draft."])
        let picture = NSBitmapImageRep(cgImage: try image("Receipt for garden furniture, paid in full."))
        try picture.representation(using: .png, properties: [:])!.write(to: docs.appendingPathComponent("receipt.png"))

        // Stands in for the engine: lists the files under `in`, and applies `ext` and `path`.
        let engine: DocumentLibrary.Engine = { request in
            let fields = try JSONSerialization.jsonObject(with: request) as? [String: Any] ?? [:]
            let kinds = (fields["ext"] as? String ?? "").split(separator: ",").map(String.init)
            let words = (fields["q"] as? String ?? "").split(separator: " ")
            let folder = fields["in"] as? String ?? words.first { $0.hasPrefix("in:") }.map { String($0.dropFirst(3)) } ?? home.path
            let path = try (fields["path"] as? String).map { try NSRegularExpression(pattern: $0) }
            var hits: [[String: Any]] = []
            for name in FileManager.default.enumerator(atPath: folder)?.allObjects as? [String] ?? [] {
                let full = folder + "/" + name
                guard kinds.contains((name as NSString).pathExtension.lowercased()),
                      path?.firstMatch(in: full, range: NSRange(full.startIndex..., in: full)) != nil || path == nil else { continue }
                let about = try FileManager.default.attributesOfItem(atPath: full)
                hits.append(["path": full, "kind": "file", "size": about[.size] as? Int ?? 0, "score": 0,
                             "mtime": Int((about[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)])
            }
            return try JSONSerialization.data(withJSONObject: ["ok": true, "hits": hits])
        }

        let store = tmp.appendingPathComponent("store/documents.sqlite"), idle = Switch(false)
        func library(_ engine: @escaping DocumentLibrary.Engine, helper: URL = helper) -> DocumentLibrary {
            DocumentLibrary(file: store, home: home.path, helper: helper, pause: .milliseconds(100), engine: engine, quiet: { idle.on })
        }
        func settled(_ library: DocumentLibrary, _ label: String, _ done: (DocumentStatus) -> Bool) async throws {
            let late = ContinuousClock.now + .seconds(90)
            var last = DocumentStatus()
            while ContinuousClock.now < late {
                last = await library.current
                if done(last) { return try check(true, label) }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw Failed(label: "\(label): \(last)")
        }
        func names(_ library: DocumentLibrary, _ text: String) async throws -> [String] {
            try await library.search(FileRequest(text, contents: true)!).hits.map(\.name).sorted()
        }

        var reader = library(engine)
        await reader.resume()
        try check(await !reader.current.on && !FileManager.default.fileExists(atPath: store.path), "off until asked for")
        try check(try await names(reader, "break clause").isEmpty, "no matches while off")
        await reader.start()
        // lease and rates are read; scan, turned, mixed and receipt need recognition.
        try await settled(reader, "stored text is read at once") { $0.unread == 0 && $0.read == 2 && $0.scans == 4 && $0.locked == 1 && $0.failed == 1 }
        try check(try await names(reader, "break clause") == ["lease.pdf", "rates (draft) [2].pdf"], "phrase in two PDFs, and not in a skipped folder")
        let hit = try await reader.search(FileRequest("break clause in:\(docs.path)", contents: true)!).hits
        try check(hit.map(\.name) == ["lease.pdf"] && hit[0].lines.map(\.page) == [2] && hit[0].lines[0].text.contains("break clause applies"), "filters, page and extract")
        try check(try await names(reader, "BREAK CLAU") == ["lease.pdf", "rates (draft) [2].pdf"], "any case, unfinished word")
        try check(try await names(reader, "clause break").isEmpty, "words in order")
        try check(try await names(reader, "break clause ext:png").isEmpty, "extension filter")
        try check(try await names(reader, "covering letter") == ["mixed.pdf"], "text beside a scanned page")
        try check(try await names(reader, "landlord consent").isEmpty, "scans wait for a quiet moment")
        let mode = try FileManager.default.attributesOfItem(atPath: store.path)[.posixPermissions] as? Int
        try check(mode == 0o600, "only this user can read the text")

        await reader.readScansNow()
        try await settled(reader, "scans are recognised on request") { $0.scans == 0 && $0.read == 6 && !$0.scanning }
        for (text, name) in [("landlord consent", "scan.pdf"), ("insurance renewal", "turned.pdf"), ("kitchen window", "mixed.pdf"), ("garden furniture", "receipt.png")] {
            try check(try await names(reader, text) == [name], "recognised \(name)")
        }
        try check(try await reader.search(FileRequest("kitchen window", contents: true)!).hits[0].lines[0].page == 2, "page of a scan")

        // Changes on disk.
        try FileManager.default.moveItem(at: docs.appendingPathComponent("scan.pdf"), to: docs.appendingPathComponent("consent.pdf"))
        try FileManager.default.removeItem(at: docs.appendingPathComponent("receipt.png"))
        try pdf(docs.appendingPathComponent("lease.pdf"), ["A shorter agreement about parking permits only."])
        try await settled(reader, "changes are followed") { $0.read == 5 && $0.unread == 0 && $0.scans == 0 }
        try check(try await names(reader, "landlord consent") == ["consent.pdf"], "a renamed scan keeps its text")
        try check(try await names(reader, "parking permits") == ["lease.pdf"], "changed text")
        try check(try await (names(reader, "break clause"), names(reader, "garden furniture")) == (["rates (draft) [2].pdf"], []), "old text is gone")

        // A new case for a name, and a stop and start.
        let small = docs.appendingPathComponent("lease.pdf")
        try FileManager.default.moveItem(at: small, to: docs.appendingPathComponent("Lease.pdf"))
        try await settled(reader, "a name in another case") { $0.read == 5 && $0.unread == 0 }
        for _ in 0..<100 where try await names(reader, "parking permits") != ["Lease.pdf"] { try await Task.sleep(for: .milliseconds(50)) }
        try check(try await names(reader, "parking permits") == ["Lease.pdf"], "found under its new name, once")
        await reader.stop()
        try pdf(docs.appendingPathComponent("extra.pdf"), ["Chimney swept before the first fire."])
        await reader.start()
        try await settled(reader, "reads again after a stop") { $0.read == 6 && $0.failed == 1 }
        try FileManager.default.removeItem(at: docs.appendingPathComponent("extra.pdf"))
        try await settled(reader, "a deleted document") { $0.read == 5 }

        // Carries on after a restart, and while idle without being asked.
        await reader.stop()
        try pdf(docs.appendingPathComponent("later.pdf"), ["Boiler serviced by the usual engineer.", "Radiators drained during the summer."], scanned: true)
        idle.on = true
        reader = library(engine)
        await reader.resume()
        try await settled(reader, "scans are read while idle") { $0.read == 6 && $0.scans == 0 }
        try check(try await (names(reader, "radiators drained"), names(reader, "landlord consent")) == (["later.pdf"], ["consent.pdf"]), "text survives a restart")

        if arguments.count > 1 { try await live(arguments[1], home, reader, { library($0, helper: $1) }, settled, check) }

        await reader.forget()
        try check(await !reader.current.on && !FileManager.default.fileExists(atPath: store.path) && !FileManager.default.fileExists(atPath: store.path + "-wal"), "forgets everything")
        try check(try await names(reader, "landlord consent").isEmpty, "nothing left to find")

        // A damaged index is rebuilt, and a helper that dies on every file does not stop the rest.
        try Data("not a database, and long enough to be taken for one".utf8).write(to: store)
        let crashing = tmp.appendingPathComponent("crash")
        try "#!/bin/sh\nread -r line\nkill -9 $$\n".write(to: crashing, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: crashing.path)
        reader = library(engine, helper: crashing)
        await reader.resume()
        try await settled(reader, "crashes are counted, not repeated") { $0.unread == 0 && $0.failed == 8 && $0.error == nil }
        await reader.forget()
        reader = library(engine, helper: tmp.appendingPathComponent("missing"))
        await reader.start()
        try await settled(reader, "a missing helper is reported") { $0.error != nil && $0.failed == 0 }
        await reader.forget()
        print("Passed \(checks) document checks")
    }

    /// The same search with the real engine choosing the files and applying the filters.
    @MainActor static func live(_ executable: URL, _ home: URL, _ other: DocumentLibrary, _ library: (@escaping DocumentLibrary.Engine, URL) -> DocumentLibrary,
                     _ settled: @MainActor (DocumentLibrary, String, (DocumentStatus) -> Bool) async throws -> Void, _ check: @MainActor (Bool, String) throws -> Void) async throws {
        await other.forget()
        // Without Full Disk Access the engine skips Documents, so its tests use a folder macOS does not guard.
        let documents = home.appendingPathComponent("Documents"), papers = home.appendingPathComponent("Papers")
        try FileManager.default.createDirectory(at: papers, withIntermediateDirectories: true)
        for name in try FileManager.default.contentsOfDirectory(atPath: documents.path) where name.hasSuffix(".pdf") {
            try FileManager.default.moveItem(at: documents.appendingPathComponent(name), to: papers.appendingPathComponent(name))
        }
        setenv("HOME", home.path, 1)
        let client = FileClient(executable: executable)
        let reader = library({ try await client.send($0) }, URL(fileURLWithPath: CommandLine.arguments[1]))
        do {
            await reader.start()
            try await settled(reader, "read through the engine") { $0.read == 6 && $0.unread == 0 && $0.scans == 0 }
            func names(_ text: String) async throws -> [String] { try await reader.search(FileRequest(text, contents: true)!).hits.map(\.name).sorted() }
            try check(try await names("break clause") == ["rates (draft) [2].pdf"], "phrase, and a path full of signs")
            try check(try await names("landlord consent in:\(home.path)/Papers mtime:<7d") == ["consent.pdf"], "filters")
            try check(try await names("landlord consent in:\(home.path)/Work").isEmpty, "another folder")
            try check(try await names("landlord consent !*.pdf").isEmpty, "a file type left out")
            try check(try await (names("landlord consent path:consent"), names("landlord consent path:lease")) == (["consent.pdf"], []), "the user's own path filter")
            await reader.forget()
        } catch {
            // First, or its next request would start the engine again.
            await reader.forget()
            try? await client.stop()
            throw error
        }
        try await client.stop()
    }

    // MARK: Making documents

    static func line(_ text: String, size: CGFloat) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont(name: "Helvetica", size: size) ?? .systemFont(ofSize: size)]))
    }

    /// A white page with one line of text, as a scanner would see it.
    static func image(_ text: String, turned: Bool = false) throws -> CGImage {
        let wide = 1700, tall = 2200
        guard let context = CGContext(data: nil, width: turned ? tall : wide, height: turned ? wide : tall, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failed(label: "bitmap") }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        if turned {
            // On its side, as paper fed the wrong way. The page's rotation puts it right.
            context.translateBy(x: CGFloat(tall), y: 0)
            context.rotate(by: .pi / 2)
        }
        context.textPosition = CGPoint(x: 150, y: 1800)
        CTLineDraw(line(text, size: 48), context)
        guard let image = context.makeImage() else { throw Failed(label: "image") }
        return image
    }

    static func pdf(_ url: URL, _ pages: [String], scanned: Bool = false, scannedFrom: Int = .max, turned: Bool = false, password: String? = nil) throws {
        var box = turned ? CGRect(x: 0, y: 0, width: 792, height: 612) : CGRect(x: 0, y: 0, width: 612, height: 792)
        var options: [CFString: Any] = [:]
        if let password { (options[kCGPDFContextUserPassword], options[kCGPDFContextOwnerPassword]) = (password, password) }
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, options as CFDictionary) else { throw Failed(label: "PDF") }
        for (index, text) in pages.enumerated() {
            context.beginPDFPage(nil)
            if scanned || index >= scannedFrom { context.draw(try image(text, turned: turned), in: box) } else {
                context.textPosition = CGPoint(x: 72, y: 700)
                CTLineDraw(line(text, size: 14), context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        guard turned else { return try (data as Data).write(to: url) }
        guard let document = PDFDocument(data: data as Data), let page = document.page(at: 0) else { throw Failed(label: "turn") }
        page.rotation = 90
        guard document.write(to: url) else { throw Failed(label: "turned PDF") }
    }
}
