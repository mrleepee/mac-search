import AppKit
import SwiftUI

/// Shows the search window when the app is opened, or opened again. A full menu bar can hide
/// the icon, behind a notch for example, so the icon must not be the only way in.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let files = FileModel()
    let mail = MailModel()
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) { show() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        show()
        return false
    }

    private func show() {
        if window == nil {
            let root = NSHostingController(rootView: Root(files: files, mail: mail))
            root.sizingOptions = [.minSize]
            let made = NSWindow(contentViewController: root)
            made.title = "Mac Search"
            made.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            made.collectionBehavior.insert(.fullScreenPrimary)
            made.isReleasedWhenClosed = false
            made.delegate = self
            var size = NSSize(width: 1100, height: 720)
            if let screen = NSScreen.main {
                let room = made.contentRect(forFrameRect: screen.visibleFrame).size
                size = NSSize(width: min(size.width, room.width), height: min(size.height, room.height))
            }
            made.setContentSize(size)
            made.center()
            // Remembers the size and place from now on.
            made.setFrameAutosaveName("search")
            window = made
        }
        // In the Dock and the app switcher while the window is open.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { NSApp.setActivationPolicy(.accessory) }
}

/// The search window: file search and mail search, one at a time.
struct Root: View {
    @ObservedObject var files: FileModel
    @ObservedObject var mail: MailModel
    @AppStorage("source") private var source = "files"

    var body: some View {
        VStack(spacing: 0) {
            Picker("Search in", selection: $source) {
                Text("Files").tag("files")
                Text("Mail").tag("mail")
            }.pickerStyle(.segmented).labelsHidden().frame(width: 200).padding(.top, 10)
            if source == "mail" { Palette(model: mail) } else { FilesView(model: files) }
        }
    }
}

@MainActor
final class FileModel: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { refresh() } } }
    @Published var contents = false { didSet { if contents != oldValue { refresh() } } }
    @Published private(set) var reply = FileReply()
    @Published var selected: String?
    @Published private(set) var error: String?
    /// What went wrong with an action on a result. The results stay.
    @Published private(set) var notice: String?
    /// The first index is being built: its progress.
    @Published private(set) var progress: String?
    @Published private(set) var searched = false
    /// Nothing was found, and some files are still to be read.
    @Published private(set) var looking = false
    @Published private(set) var fullDiskAccess = true
    @Published private(set) var started: Bool

    private let client = FileClient(executable: Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/fsearch"))
    private var generation = 0
    /// The results on screen answer the query as typed.
    private var fresh = true
    /// When Return was pressed before they did.
    private var opensFirst: Date?
    private enum Outcome { case done, indexing, unfinished(unread: Bool) }
    private var worker: Task<Void, Never>?

    init() {
        // Indexing the whole disk waits for a click, unless this Mac already has an index.
        let index = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FSearch/index.bin")
        started = FileManager.default.fileExists(atPath: index.path)
        if started { start() }
    }

    var hit: FileHit? { reply.hits.first { $0.id == selected } }

    func start() {
        started = true
        Task {
            while true {
                do {
                    fullDiskAccess = try FileRequest.fullDiskAccess(await client.send(FileRequest.status))
                    progress = nil
                    return
                } catch FileFailure.indexing(let text) {
                    progress = text
                    try? await Task.sleep(for: .milliseconds(500))
                } catch {
                    self.error = error.localizedDescription
                    return
                }
            }
        }
    }

    /// Full Disk Access applies to a process from its launch on.
    func restart() {
        Task {
            do {
                try await client.stop()
                start()
                refresh()
            } catch { notice = error.localizedDescription }
        }
    }

    /// Answer the newest query. While one is being answered, those typed since wait, and only the last is asked.
    private func refresh() {
        generation += 1
        fresh = false
        opensFirst = nil
        guard worker == nil else { return }
        worker = Task {
            var answered = 0, asked = 0, tries = 0
            while answered != generation {
                let current = generation
                if current != asked { (asked, tries) = (current, 0) }
                // Names take well under a millisecond. Reading files is worth a pause in the typing.
                if contents, tries == 0 {
                    try? await Task.sleep(for: .milliseconds(120))
                    if current != generation { continue }
                }
                // Slow folders get longer each time, then an honest "stopped". Files waiting to be indexed get a few minutes.
                switch await answer(current, budget: [nil, 1000, 2000][min(tries, 2)]) {
                case .done: answered = current
                case .indexing: break
                case .unfinished(let unread):
                    tries += 1
                    if tries >= (unread ? 40 : 3) { answered = current }
                }
                if answered == current {
                    looking = false
                    continue
                }
                for _ in 0..<20 where current == generation { try? await Task.sleep(for: .milliseconds(50)) }
            }
            worker = nil
        }
    }

    private func answer(_ current: Int, budget: Int?) async -> Outcome {
        guard let request = FileRequest(query, contents: contents) else {
            show(FileReply(), searched: false)
            return .done
        }
        do {
            let data = try await client.send(request.encoded(budget: budget))
            let found = try await Task.detached(priority: .userInitiated) { try FileRequest.reply(data) }.value
            let unfinished = found.hits.isEmpty && (found.partial || found.unread > 0)
            if current == generation {
                show(found, searched: true)
                looking = unfinished
            }
            return unfinished ? .unfinished(unread: found.unread > 0) : .done
        } catch FileFailure.indexing(let text) {
            if current == generation {
                show(FileReply(), searched: false)
                progress = text
            }
            return .indexing
        } catch {
            if current == generation {
                show(FileReply(), searched: true)
                self.error = error.localizedDescription
            }
        }
        return .done
    }

    private func show(_ found: FileReply, searched: Bool) {
        reply = found
        self.searched = searched
        error = nil
        notice = nil
        progress = nil
        selected = found.hits.first?.id
        fresh = true
        // After a longer wait, a file opening would be a surprise.
        let opens = opensFirst.map { $0.timeIntervalSinceNow > -2 } ?? false
        opensFirst = nil
        if opens, let hit { open(hit) }
    }

    func move(_ step: Int) {
        guard let at = reply.hits.firstIndex(where: { $0.id == selected }) else { return }
        selected = reply.hits[min(max(at + step, 0), reply.hits.count - 1)].id
    }

    /// Return: open the selected result, once the results match what was typed.
    func submit() {
        if !fresh { opensFirst = Date() } else if let hit { open(hit) }
    }

    func open(_ hit: FileHit) {
        if !NSWorkspace.shared.open(hit.url) { notice = "Could not open \(hit.name). It may have been moved or deleted." }
    }

    func reveal(_ hit: FileHit) { NSWorkspace.shared.activateFileViewerSelecting([hit.url]) }

    func copyPath(_ hit: FileHit) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hit.path, forType: .string)
    }
}

struct FilesView: View {
    @ObservedObject var model: FileModel
    @FocusState private var focused: Bool
    @State private var help = false

    var body: some View {
        VStack(spacing: 0) {
            field
            Divider()
            if model.started {
                if !model.fullDiskAccess { access }
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                welcome
            }
            Divider()
            footer
        }
        .frame(minWidth: 740, maxWidth: .infinity, minHeight: 504, maxHeight: .infinity)
        .onAppear { focused = true }
        .onChange(of: model.started) { focused = true }
    }

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(model.contents ? "Search inside files" : "Search files and folders by name", text: $model.query)
                .textFieldStyle(.plain).font(.title3).focused($focused).disabled(!model.started)
                .onSubmit { model.submit() }
                .onKeyPress(.downArrow) { model.move(1); return .handled }
                .onKeyPress(.upArrow) { model.move(-1); return .handled }
            if !model.query.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { model.query = "" }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
            }
            Picker("Look in", selection: $model.contents) {
                Text("Names").tag(false)
                Text("Contents").tag(true)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            Button("Search tips", systemImage: "questionmark.circle") { help.toggle() }
                .labelStyle(.iconOnly).buttonStyle(.plain).popover(isPresented: $help) { tips }
        }.padding(16)
    }

    private var tips: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Find a file").font(.headline)
            Text("Type part of a name. Small typos are fine. Add filters to narrow it down.")
            Text("invoice ext:pdf\nreport in:~/Documents mtime:<7d\ntype:image size:>5mb\nkind:folder photos\n'exact ^starts ends$ !without")
                .font(.system(.body, design: .monospaced)).textSelection(.enabled)
            Text("Contents looks for your text inside files. Filters such as ext: and in: work there too.")
            Text("Return opens the selected file.").foregroundStyle(.secondary)
        }.padding(18).frame(width: 380)
    }

    private var welcome: some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.text.magnifyingglass").font(.system(size: 42, weight: .light)).foregroundStyle(.tint)
            Text("Search your files").font(.title.bold())
            Text("Mac Search lists the files on this Mac and keeps the list current in the background.\nThe index stays on this Mac and can take several hundred megabytes.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(3)
            Button("Index this Mac") { model.start() }.buttonStyle(.borderedProminent).controlSize(.large)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var access: some View {
        HStack {
            Label("Protected folders are left out until Mac Search has Full Disk Access.", systemImage: "lock.shield")
            Spacer()
            Button("Open Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(url) }
            }
            Button("Check again") { model.restart() }
        }.font(.callout).controlSize(.small).padding(.horizontal, 14).padding(.vertical, 8)
    }

    @ViewBuilder private var content: some View {
        if let error = model.error {
            ContentUnavailableView(error, systemImage: "text.magnifyingglass")
        } else if !model.reply.hits.isEmpty {
            HSplitView {
                results.frame(minWidth: 260, idealWidth: 360, maxWidth: 600)
                preview.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity).layoutPriority(1)
            }
        } else if let progress = model.progress {
            ProgressView { Text("Listing the files on this Mac…"); Text(progress).font(.caption).foregroundStyle(.secondary) }
        } else if model.looking {
            ContentUnavailableView("No matches yet", systemImage: "doc", description: Text("Still reading your files. Matches appear here when they are found."))
        } else if model.searched, model.reply.partial || model.reply.unread > 0 {
            ContentUnavailableView("No matches in the files read", systemImage: "doc", description: Text("Not every file could be read in time. Add in: and a folder to search fewer files."))
        } else if model.searched {
            ContentUnavailableView("No matches", systemImage: "doc", description: Text("Try fewer words or remove a filter."))
        } else {
            ContentUnavailableView("Start typing", systemImage: "doc.text.magnifyingglass",
                                   description: Text(model.contents ? "Finds text inside your files." : "Finds files and folders anywhere on this Mac."))
        }
    }

    private var results: some View {
        ScrollViewReader { scroll in
            List(model.reply.hits, selection: $model.selected) { hit in
                HStack(spacing: 8) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: hit.path)).resizable().frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hit.name).fontWeight(.medium)
                        if let line = hit.lines.first { Text(line.text.trimmingCharacters(in: .whitespaces)).font(.callout) }
                        Text(hit.folder).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                    }.lineLimit(1)
                }
                .padding(.vertical, 3).tag(hit.id).onDrag { NSItemProvider(object: hit.url as NSURL) }
            }
            .listStyle(.sidebar).scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: String.self) { ids in
                if let hit = model.reply.hits.first(where: { ids.contains($0.id) }) { actions(hit) }
            } primaryAction: { ids in
                if let hit = model.reply.hits.first(where: { ids.contains($0.id) }) { model.open(hit) }
            }
            .onChange(of: model.selected) { _, id in if let id { scroll.scrollTo(id) } }
        }
    }

    @ViewBuilder private func actions(_ hit: FileHit) -> some View {
        Button("Open") { model.open(hit) }
        Button("Show in Finder") { model.reveal(hit) }
        Button("Copy path") { model.copyPath(hit) }
    }

    @ViewBuilder private var preview: some View {
        if let hit = model.hit {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: hit.path)).resizable().frame(width: 64, height: 64)
                    Text(hit.name).font(.title2.bold())
                    Text((hit.path as NSString).abbreviatingWithTildeInPath).foregroundStyle(.secondary)
                    HStack {
                        if !hit.isFolder, let size = hit.size { Text(size.formatted(.byteCount(style: .file))) }
                        if let date = hit.modified { Text("Modified \(date.formatted(date: .abbreviated, time: .shortened))") }
                    }.font(.caption).foregroundStyle(.secondary)
                    HStack { actions(hit) }
                    if !hit.lines.isEmpty {
                        Divider()
                        ForEach(hit.lines, id: \.number) { line in
                            HStack(alignment: .firstTextBaseline) {
                                Text("\(line.number)").foregroundStyle(.secondary)
                                Text(line.text)
                            }.font(.system(.callout, design: .monospaced))
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(18)
            }.id(hit.id)
        }
    }

    private var footer: some View {
        HStack {
            if let notice = model.notice {
                Label(notice, systemImage: "exclamationmark.triangle").font(.caption).lineLimit(1)
            } else {
                Label("Index stays on this Mac", systemImage: "internaldrive").foregroundStyle(.secondary).font(.caption)
            }
            Spacer()
            if model.reply.unread > 0 { Text("Still reading \(model.reply.unread) files").foregroundStyle(.secondary) }
            if !model.reply.hits.isEmpty {
                let count = model.reply.hits.count
                Text(count == FileRequest.limit || model.reply.partial ? "First \(count) matches" : "\(count) \(count == 1 ? "match" : "matches")")
                    .foregroundStyle(.secondary)
            }
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }.controlSize(.small).padding(.horizontal, 14).padding(.vertical, 10)
    }
}
