import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct MacSearchApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra("Mac Search", systemImage: "magnifyingglass.circle.fill") {
            Root(files: delegate.files, mail: delegate.mail).frame(width: 740, height: 550)
        }.menuBarExtraStyle(.window).commands {
            // Without a window scene, SwiftUI leaves these out.
            CommandGroup(replacing: .saveItem) {
                Button("Close") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")
            }
            CommandGroup(after: .toolbar) {
                Button("Toggle Full Screen") { NSApp.keyWindow?.toggleFullScreen(nil) }.keyboardShortcut("f", modifiers: [.control, .command])
            }
        }
    }
}

@MainActor
final class MailModel: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { limit = Self.page; search() } } }
    @Published var newest = false { didSet { limit = Self.page; search() } }
    @Published var grouped = true { didSet { limit = Self.page; search() } }
    @Published var batch: MailImport?
    @Published var results = MailResults()
    @Published var terms: [String] = []
    @Published var selected: Int?
    @Published var error: String?
    @Published var loading = false
    @Published var demo = false
    private static let page = 100
    private var limit = MailModel.page
    private var worker: Task<Void, Never>?
    private var reader: Task<Void, Never>?

    func clear() {
        reader?.cancel()
        worker?.cancel()
        reader = nil
        worker = nil
        batch = nil
        results = MailResults()
        selected = nil
        terms = []
        error = nil
        loading = false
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
        if urls.isEmpty {
            demo = true
            batch = try? MailImport.demo()
            return search()
        }
        loading = true
        reader = Task {
            // Show what has been read so far, skipping updates that arrive
            // faster than the list can use them.
            let (updates, feed) = AsyncStream.makeStream(of: MailImport.self, bufferingPolicy: .bufferingNewest(1))
            async let complete = Self.read(urls, into: feed)
            do {
                for await partial in updates {
                    // Clear mail may have run since this update was sent.
                    try Task.checkCancellation()
                    batch = partial
                    if partial.count > 0 { search(keeping: true) }
                    try await Task.sleep(for: .milliseconds(300))
                }
                let mail = try await complete
                try Task.checkCancellation()
                batch = mail
                loading = false
                search(keeping: true)
            } catch {
                // A newer selection or Clear mail owns the state after a cancel.
                guard !Task.isCancelled else { return }
                clear()
                self.error = (error as? MailImport.Failure)?.errorDescription ?? "Could not read this export. Choose a local file."
            }
        }
    }

    private nonisolated static func read(_ urls: [URL], into feed: AsyncStream<MailImport>.Continuation) async throws -> MailImport {
        defer { feed.finish() }
        return try await MailImport.load(urls) { feed.yield($0) }
    }

    /// Replaces the results once new ones are ready, so the list stays put
    /// while typing. `keeping` also preserves the selected message.
    func search(keeping: Bool = false) {
        worker?.cancel()
        worker = nil
        guard let batch else { return }
        let known = Dictionary(results.groups.flatMap(\.letters).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        worker = Task { [query, newest, grouped, limit] in
            do {
                let search = try MailSearch(query, typing: true)
                let found = try await search.results(batch, newest: newest, grouped: grouped, limit: limit, known: known)
                try Task.checkCancellation()
                terms = search.highlights
                results = found
                error = nil
                let kept = keeping && found.groups.contains { $0.letters.contains { $0.id == selected } }
                if !kept { selected = found.groups.first?.letters.first?.id }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    func showMore() {
        guard results.shown >= limit, results.shown < results.messages else { return }
        limit = results.shown + 2 * Self.page
        search(keeping: true)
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
            if let batch = model.batch {
                controls(batch)
                Divider()
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 6)
                    Divider()
                }
                if model.results.groups.isEmpty {
                    ContentUnavailableView(model.loading ? "No matches yet" : "No matches", systemImage: "envelope",
                                           description: Text(model.loading ? "Still reading the export." : "Try a shorter search or remove a filter."))
                } else {
                    HSplitView {
                        results.frame(minWidth: 260, idealWidth: 360, maxWidth: 600)
                        preview.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity).layoutPriority(1)
                    }
                }
            } else if model.loading {
                Spacer()
                ProgressView("Reading the selected export…")
                Spacer()
            } else {
                welcome
            }
            Divider()
            footer
        }
        .frame(minWidth: 740, maxWidth: .infinity, minHeight: 504, maxHeight: .infinity)
        .onAppear { focused = true }
        .onChange(of: model.batch == nil) { _, empty in focused = !empty }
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
            if model.loading {
                ProgressView(value: batch.progress).frame(width: 90)
                Text("Reading \(batch.progress.formatted(.percent.precision(.fractionLength(0))))").fontWeight(.medium).monospacedDigit()
            } else {
                Text(model.demo ? "Sample mail" : "Imported \(batch.loaded.formatted(date: .omitted, time: .shortened))")
                    .fontWeight(.medium)
            }
            Text("\(batch.count) loaded · \(batch.missing) without text · \(batch.skipped) skipped")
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
            ForEach(model.results.groups) { group in
                ForEach(group.letters) { letter in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            marked(letter.senderName).fontWeight(.semibold)
                            Spacer()
                            if !letter.attachments.isEmpty { Image(systemName: "paperclip") }
                            if let date = letter.sent { Text(date.formatted(.dateTime.day().month(.abbreviated).year(.twoDigits))).font(.caption).foregroundStyle(.secondary) }
                        }
                        marked(letter.subject)
                        marked(letter.snippet).font(.callout).foregroundStyle(.secondary)
                    }
                    .lineLimit(1).padding(.vertical, 5)
                    .padding(.leading, group.letters.first?.id == letter.id ? 0 : 16)
                    .tag(letter.id)
                }
            }
            if model.results.shown < model.results.messages {
                Text("Loading more…").font(.caption).foregroundStyle(.secondary).onAppear { model.showMore() }
                    .id(model.results.shown)
            }
        }.listStyle(.sidebar).scrollContentBackground(.hidden)
    }

    @ViewBuilder private var preview: some View {
        if let item = model.results.groups.lazy.compactMap({ group in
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
                    marked(item.body.isEmpty ? "No message text available." : item.preview)
                        .lineSpacing(4)
                    if item.shortened { Text("Preview shortened").foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(18)
            }.id(item.id)
        } else { Text("Select a message").foregroundStyle(.secondary) }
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
                Text(model.grouped ? "\(model.results.threads) threads" : "\(model.results.messages) messages").foregroundStyle(.secondary)
                Button("Replace…") { model.choose() }
                Button("Clear mail") { model.clear() }
            }
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }.controlSize(.small).padding(.horizontal, 14).padding(.vertical, 10)
    }
}
