import Foundation

@main enum MailTests {
    static func main() throws {
        var checks = 0
        func check(_ success: Bool, _ label: String) {
            guard success else { fatalError(label) }
            checks += 1
        }
        let demo = try MailImport.demo()
        let mail = demo.letters
        func search(_ query: String) throws -> [ResultGroup] { try MailSearch(query).results(mail) }
        check(mail.count == 3 && demo.skipped == 0, "mbox separators")
        check(try search("").count == 2, "thread grouping")
        check(try search("renewal").first?.letters.count == 2, "group replies")
        check(try search(#"from:alex subject:"lease renewal" after:2026-09-01 has:attachment"#).count == 1, "compound query")
        check(try search("to:alex from:sam").first?.letters.first?.from.contains("Sam") == true, "to and from")
        check(try search("from:sofia").first?.letters.first?.from.hasPrefix("Sofía") == true, "encoded sender")
        check(try search("from:soifa").count == 1, "transposed name")
        check(try search("from:sofia mailbox:archive").isEmpty, "excluded mailbox")
        check(try search("account:work mailbox:inbox").count == 1, "account")
        check(try search("account:missing").isEmpty, "excluded account")
        check(try search("body:XZ492").count == 1, "HTML body")
        check(try search("attachment:terms.pdf").count == 1, "attachment name")
        check(try search("searchable").isEmpty, "no attachment payload")
        check(try search(#"body:"break clause""#).count == 1, "exact phrase")
        check(try search(#"body:"break March""#).isEmpty, "noncontiguous phrase")
        check(try search("before:2026-09-01").isEmpty, "before")
        check(try search("after:2026-10-01").count == 1, "after")
        check(try MailSearch("").results(mail + [mail[0]], grouped: false).count == 3, "duplicate message ID")
        check(try MailSearch("").results(mail, newest: true)[0].letters[0].subject == "Your train tickets", "date sort")
        check(mail[0].mailURL?.scheme == "message" && mail[2].mailURL == nil, "Mail links require an ID")
        for bad in ["before:2026-02-30", "after:garbage", "subject:","from:\"Alex","has:remote"] {
            check((try? MailSearch(bad)) == nil, "reject \(bad)")
        }
        check(MIME.words("=?utf-8?B?UmVuZXdhbA==?=") == "Renewal", "base64 encoded header")
        var files: [String] = []
        check(MIME("Content-Transfer-Encoding: base64\n\nSGVsbG8=").text(attachments: &files) == "Hello", "base64 text")
        check(MIME("Content-Transfer-Encoding: quoted-printable\n\ncaf=C3=A9=\n!").text(attachments: &files) == "café!", "quoted printable")
        check(MIME("Content-Type: text/html\n\n<style>bad</style><img src='https://invalid.test'>OK<script>bad</script>").text(attachments: &files) == "OK", "inert HTML")
        var extra = MailImport()
        try extra.parse("From: Alex <a@example.test>\n\nFrom our meeting last Tuesday at 15:00\n>From the archive", mailbox: "One", mbox: true)
        check(extra.letters.first?.body == "From our meeting last Tuesday at 15:00 From the archive", "mbox body lines")
        check(extra.letters.first?.senderName == "Alex", "sender display name")
        let tmp = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let package = tmp.appendingPathComponent("Work.mbox")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let path = package.appendingPathComponent("mbox")
        let eml = tmp.appendingPathComponent("Note.eml")
        let raw = "From: Taylor\r\nSubject: Agenda\r\n\tfor Monday\r\n\r\nMeeting"
        try raw.write(to: path, atomically: false, encoding: .utf8)
        try raw.write(to: eml, atomically: false, encoding: .utf8)
        let loaded = try MailImport.load([package, eml])
        check(loaded.letters.count == 2 && loaded.letters[0].subject == "Agenda for Monday", "Apple export and EML")
        check(try String(contentsOf: path, encoding: .utf8) == raw, "read-only import")
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: eml)
        check((try? MailImport.load([package])) == nil, "no symlink in package")
        check((try? MailImport.load([])) == nil, "empty selection")
        print("Passed \(checks) Mail checks")
    }
}
