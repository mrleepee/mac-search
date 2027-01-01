import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct MacSearchApp: App {
    @StateObject private var files = FileModel()
    @StateObject private var mail = MailModel()

    var body: some Scene {
        MenuBarExtra("Mac Search", systemImage: "magnifyingglass.circle.fill") {
            Root(files: files, mail: mail)
        }.menuBarExtraStyle(.window)
    }
}

@MainActor
final class MailModel: ObservableObject {
    @Published var query = "" { didSet { search() } }
    @Published var newest = false { didSet { search() } }
    @Published var grouped = true { didSet { search() } }
    @Published var batch: MailImport?
    @Published var groups: [ResultGroup] = []
    @Published var terms: [String] = []
    @Published var selected: UUID?
    @Published var error: String?
    @Published var loading = false
    @Published var demo = false
    private var worker: Task<Void, Never>?
    private var pending: Task<[ResultGroup], Error>?

    func clear() {
        worker?.cancel()
        pending?.cancel()
        pending = nil
        worker = nil
        batch = nil
        groups = []
        selected = nil
        terms = []
        error = nil
        demo = false
        query = ""
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.title = "Choose exported mail"
        panel.message = "Choose .eml files or .mbox exports. Loading replaces the current selection."
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = ["mbox", "eml"].compactMap { UTType(filenameExtension: $0) }
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { load(panel.urls) }
    }

    func load(_ urls: [URL]) {
        clear()
        loading = true
        demo = urls.isEmpty
        Task {
            defer { loading = false }
            do {
                batch = try await Task.detached(priority: .userInitiated) {
                    try urls.isEmpty ? MailImport.demo() : MailImport.load(urls)
                }.value
                search()
            } catch {
                self.error = (error as? MailImport.Failure)?.errorDescription ?? "Could not read this export. Choose a local file."
            }
        }
    }

    func search() {
        worker?.cancel()
        pending?.cancel()
        pending = nil
        worker = nil
        selected = nil
        groups = []
        terms = []
        error = nil
        guard let batch else { return }
        worker = Task {
            do {
                try await Task.sleep(for: .milliseconds(100))
                let search = try MailSearch(query)
                let task = Task.detached(priority: .userInitiated) { [newest, grouped] in
                    try search.results(batch.letters, newest: newest, grouped: grouped)
                }
                pending = task
                let found = try await task.value
                try Task.checkCancellation()
                terms = search.highlights
                groups = found
                selected = found.first?.letters.first?.id
            } catch is CancellationError { return }
            catch { self.error = error.localizedDescription }
        }
    }

    func openMail(_ url: URL) {
        guard !demo, let mail = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.mail") else { return }
        NSWorkspace.shared.open([url], withApplicationAt: mail, configuration: NSWorkspace.OpenConfiguration())
    }
}

struct Palette: View {
    @ObservedObject var model: MailModel
    @FocusState private var focused: Bool
    @State private var help = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search mail or try from:alex has:attachment", text: $model.query)
                    .textFieldStyle(.plain).font(.title3).focused($focused)
                    .disabled(model.batch == nil)
                if !model.query.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { model.query = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                }
                Button("Search tips", systemImage: "questionmark.circle") { help.toggle() }
                    .labelStyle(.iconOnly).buttonStyle(.plain).popover(isPresented: $help) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Find a message").font(.headline)
                            Text("Combine terms or quote a phrase. Dates use local time.")
                            Text("from:alex subject:\"lease renewal\"\nafter:2026-09-01 before:2026-10-01\nhas:attachment attachment:pdf\nto:sam body:friday mailbox:Inbox account:work")
                                .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        }.padding(18)
                    }
            }.padding(16)
            Divider()
            if model.loading {
                Spacer()
                ProgressView("Reading the selected export…")
                Spacer()
            } else if let batch = model.batch {
                controls(batch)
                Divider()
                if let error = model.error {
                    ContentUnavailableView(error, systemImage: "text.magnifyingglass")
                } else if model.groups.isEmpty {
                    ContentUnavailableView("No matches", systemImage: "envelope", description: Text("Try a shorter search or remove a filter."))
                } else {
                    HStack(spacing: 0) {
                        results.frame(width: 295)
                        Divider()
                        preview.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else {
                welcome
            }
            Divider()
            footer
        }
        .frame(width: 740, height: 504)
        .onAppear { focused = true }
        .onChange(of: model.loading) { _, loading in focused = !loading }
    }

    private var welcome: some View {
        VStack(spacing: 16) {
            Image(systemName: "envelope.open").font(.system(size: 42, weight: .light)).foregroundStyle(.tint)
            Text("Search your mail").font(.title.bold())
            Text("In Apple Mail, select a mailbox and choose Mailbox → Export Mailbox.\nOpen the exported .mbox here, or select individual .eml files.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(3)
            HStack {
                Button("Open exported mail…") { model.choose() }.buttonStyle(.borderedProminent)
                Button("Try sample mail") { model.load([]) }
            }.controlSize(.large)
            if let error = model.error { Text(error).foregroundStyle(.red) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func controls(_ batch: MailImport) -> some View {
        HStack(spacing: 12) {
            Text(model.demo ? "Sample mail" : "Imported \(batch.loaded.formatted(date: .omitted, time: .shortened))")
                .fontWeight(.medium)
            Text("\(batch.letters.count) loaded · \(batch.missing) without text · \(batch.skipped) skipped")
                .foregroundStyle(.secondary)
            Spacer()
            Toggle("Threads", isOn: $model.grouped).toggleStyle(.checkbox)
            Picker("Sort", selection: $model.newest) {
                Text("Relevance").tag(false)
                Text("Newest").tag(true)
            }.labelsHidden().frame(width: 112)
        }.font(.callout).padding(.horizontal, 14).padding(.vertical, 8)
    }

    private var results: some View {
        List(selection: $model.selected) {
            ForEach(model.groups) { group in
                ForEach(group.letters) { letter in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            marked(letter.senderName).fontWeight(.semibold)
                            Spacer()
                            if !letter.attachments.isEmpty { Image(systemName: "paperclip") }
                            if let date = letter.sent { Text(date.formatted(.dateTime.day().month(.abbreviated).year(.twoDigits))).font(.caption).foregroundStyle(.secondary) }
                        }
                        marked(letter.subject)
                        marked(snippet(letter.body)).font(.callout).foregroundStyle(.secondary)
                    }
                    .lineLimit(1).padding(.vertical, 5)
                    .padding(.leading, group.letters.first?.id == letter.id ? 0 : 16)
                    .tag(letter.id)
                }
            }
        }.listStyle(.sidebar).scrollContentBackground(.hidden)
    }

    @ViewBuilder private var preview: some View {
        if let item = model.groups.lazy.compactMap({ group in
            group.letters.first(where: { $0.id == model.selected })
        }).first {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    marked(item.subject).font(.title2.bold())
                    marked(item.from).fontWeight(.medium)
                    if !item.to.isEmpty { marked("To  " + item.to).foregroundStyle(.secondary) }
                    HStack {
                        Label(item.mailbox, systemImage: "tray")
                        Spacer()
                        if let sent = item.sent { Text(sent.formatted(date: .abbreviated, time: .shortened)) }
                    }.font(.caption).foregroundStyle(.secondary)
                    if let url = item.mailURL, !model.demo {
                        Button("Open in Mail", systemImage: "arrow.up.forward.app") { model.openMail(url) }
                    }
                    Divider()
                    if !item.attachments.isEmpty {
                        Label(item.attachments.joined(separator: ", "), systemImage: "paperclip").foregroundStyle(.secondary)
                    }
                    marked(item.body.isEmpty ? "No message text available." : String(item.body.prefix(12000)))
                        .lineSpacing(4)
                    if item.body.count > 12000 { Text("Preview shortened").foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(18)
            }.id(item.id)
        } else { Text("Select a message").foregroundStyle(.secondary) }
    }

    private func snippet(_ body: String) -> String {
        for word in model.terms.prefix(8) {
            if let hit = body.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) {
                let start = body.index(hit.lowerBound, offsetBy: -14, limitedBy: body.startIndex) ?? body.startIndex
                return (start == body.startIndex ? "" : "…") + String(body[start...].prefix(140))
            }
        }
        return String(body.prefix(140))
    }

    private func marked(_ value: String) -> Text {
        var result = AttributedString(value)
        for word in model.terms.prefix(8) {
            if let range = result.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) {
                result[range].backgroundColor = Color.orange.opacity(0.32)
            }
        }
        return Text(result)
    }

    private var footer: some View {
        HStack {
            Label("In memory · No agent sharing", systemImage: "lock")
                .foregroundStyle(.secondary).font(.caption)
            Spacer()
            if model.batch != nil {
                Text("\(model.groups.count) \(model.grouped ? "threads" : "messages")").foregroundStyle(.secondary)
                Button("Replace…") { model.choose() }
                Button("Clear mail") { model.clear() }
            }
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }.controlSize(.small).padding(.horizontal, 14).padding(.vertical, 10)
    }
}
