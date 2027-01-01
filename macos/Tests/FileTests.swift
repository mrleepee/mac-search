import Foundation

/// With no argument, checks the protocol against a stand-in engine. With the path of a built
/// `fsearch`, also runs real searches. That lists the whole disk into a temporary index.
@main enum FileTests {
    /// Thrown, so that a failure still stops the engine and removes its files.
    struct Failed: Error { let label: String }

    static func main() async throws {
        var checks = 0
        func check(_ success: Bool, _ label: String) throws {
            guard success else { throw Failed(label: label) }
            checks += 1
        }
        func asked(_ text: String, contents: Bool = true) -> [String?] {
            FileRequest(text, contents: contents).map { [$0.query, $0.pattern] } ?? []
        }
        try check(FileRequest("  ", contents: false) == nil, "nothing typed")
        try check(asked("main ext:rs", contents: false) == ["main ext:rs", nil], "names go through as typed")
        try check(asked("ext:rs break clause in:~/Work") == ["ext:rs in:~/Work", "break clause"], "filters apart from text")
        try check(asked(#""break clause" in:"~/My Work""#) == [#"in:"~/My Work""#, "break clause"], "quotes group")
        try check(asked(#"say "hi" now"#) == ["", #"say "hi" now"#], "inner quotes are text")
        try check(asked("ext:rs").isEmpty, "filters alone do not read files")
        try check(asked("std::fs http://x") == ["", "std::fs http://x"], "colons in text")
        try check(asked("todo *.rs !test/ a[0]") == ["*.rs !test/", "todo a[0]"], "globs apart from text")
        try check(asked("ext:rs regex:fn") == ["ext:rs regex:fn", nil], "explicit content filter")
        func failure(_ json: String) -> FileFailure? {
            do { _ = try FileRequest.reply(Data(json.utf8)); return nil } catch { return error as? FileFailure }
        }
        try check(failure(#"{"ok":false,"error":"indexing: 1.0M entries so far"}"#) == .indexing("indexing: 1.0M entries so far"), "first index")
        try check(failure(#"{"ok":false,"error":"unknown type x"}"#) == .query("unknown type x"), "bad filter")
        try check(failure("{}") != nil, "unreadable answer")
        try check(try !FileRequest.fullDiskAccess(Data(#"{"ok":true,"full_disk_access":false}"#.utf8)), "no disk access")

        let tmp = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // A stand-in that answers one request per run, so the second needs a new connection.
        let fake = tmp.appendingPathComponent("fake")
        try """
        #!/bin/sh
        read -r line
        echo '{"ok":true,"hits":[{"path":"/a/b.txt","kind":"file","size":3,"mtime":5,"score":1},{"path":"/a/c","kind":"dir","size":0,"mtime":5,"score":1}]}'
        """.write(to: fake, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        let client = FileClient(executable: fake)
        for _ in 0..<3 {
            let hits = try FileRequest.reply(await client.send(FileRequest("b", contents: false)!.encoded())).hits
            try check(hits.map(\.name) == ["b.txt", "c"] && hits[1].isFolder && hits[0].size == 3, "answer after a reconnect")
        }
        let missing = FileClient(executable: tmp.appendingPathComponent("missing"))
        do { _ = try await missing.send(FileRequest.status); try check(false, "missing engine") } catch { try check(error is FileFailure, "missing engine") }

        if let path = CommandLine.arguments.dropFirst().first { try await live(URL(fileURLWithPath: path), in: tmp, check) }
        print("Passed \(checks) file checks")
    }

    @MainActor static func live(_ engine: URL, in tmp: URL, _ check: @MainActor (Bool, String) throws -> Void) async throws {
        // The engine keeps its index under HOME. Short, because a socket path must be.
        let home = tmp.appendingPathComponent("h")
        let docs = home.appendingPathComponent("Docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try "The break clause applies in March.\n".write(to: docs.appendingPathComponent("studio-lease.txt"), atomically: false, encoding: .utf8)
        setenv("HOME", home.path, 1)
        let client = FileClient(executable: engine)
        func find(_ text: String, contents: Bool = false) async throws -> [FileHit] {
            try FileRequest.reply(await client.send(FileRequest(text, contents: contents)!.encoded())).hits
        }
        do {
            let scope = " in:\(docs.path)"
            try check(try await find("studio" + scope).map(\.name) == ["studio-lease.txt"], "name")
            try check(try await find("studoi lease" + scope).count == 1, "name with a typo")
            try check(try await find("absent" + scope).isEmpty, "no match")
            let hit = try await find("break clause" + scope, contents: true).first
            try check(hit?.lines == [.init(number: 1, text: "The break clause applies in March.")] && hit?.size == 35, "text in a file")
            var ready = false
            for _ in 0..<600 where !ready {
                do { _ = try FileRequest.fullDiskAccess(await client.send(FileRequest.status)); ready = true } catch FileFailure.indexing {
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
            try check(ready, "whole disk listed")
            try check(try await find("studio-lease.txt").contains { $0.name == "studio-lease.txt" }, "whole disk search")
            try "x".write(to: docs.appendingPathComponent("brand-new-note.txt"), atomically: false, encoding: .utf8)
            var seen = false
            for _ in 0..<2400 where !seen {
                seen = try await find("brand-new-note" + scope).count == 1
                if !seen { try await Task.sleep(for: .milliseconds(50)) }
            }
            try check(seen, "new file appears")
            try await client.stop()
            try check(try await find("studio" + scope).count == 1, "search after a restart")
        } catch {
            try? await client.stop()
            throw error
        }
        try await client.stop()
    }
}
