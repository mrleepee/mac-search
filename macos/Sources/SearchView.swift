import SwiftUI

/// The search window: one box, one list, and a preview.
struct SearchView: View {
    @ObservedObject var model: SearchModel
    @ObservedObject private var agents: AgentModel
    private let showAgents: () -> Void
    @ObservedObject private var files: FileModel
    @ObservedObject private var mail: MailModel
    @FocusState private var focused: Bool
    @State private var help = false
    @State private var forgetting = false
    /// The offer to read PDFs and scans was turned down. The Documents menu still has it.
    @AppStorage("documentsDeclined") private var declined = false

    init(model: SearchModel, agents: AgentModel, showAgents: @escaping () -> Void) {
        self.model = model
        self.agents = agents
        self.showAgents = showAgents
        files = model.files
        mail = model.mail
    }

    private var usesFiles: Bool { model.scope != .mail }
    private var usesMail: Bool { model.scope == .all || model.scope == .mail }

    var body: some View {
        VStack(spacing: 0) {
            field
            Divider()
            sources
            Divider()
            if let request = agents.waiting.first {
                asking(request)
                Divider()
            }
            if usesFiles, files.started, !files.fullDiskAccess {
                access
                Divider()
            }
            if usesFiles, model.scope != .names, files.started, files.reading?.on == false, !declined {
                offer
                Divider()
            }
            if let problem = model.problem, !model.rows.isEmpty {
                Label(problem, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 6)
                Divider()
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(minWidth: 740, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity)
        .onAppear { focused = true }
        .onChange(of: model.scope) { focused = true }
    }

    // MARK: The box

    private var prompt: String {
        switch model.scope {
        case .all: "Search files and mail, or ask a question"
        case .names: "Search files and folders by name"
        case .contents: "Search inside files"
        case .mail: "Search mail or try from:alex has:attachment"
        }
    }

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $model.query)
                .textFieldStyle(.plain).font(.title3).focused($focused)
                .onSubmit { model.submit() }
                .onKeyPress(.downArrow) { model.move(1); return .handled }
                .onKeyPress(.upArrow) { model.move(-1); return .handled }
            if !model.query.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { model.query = "" }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
            }
            Button("Ask") { model.answer() }.keyboardShortcut(.return, modifiers: .command)
                .disabled(Question(model.query) == nil).help("Answer this from your files and mail, on this Mac (⌘Return)")
            Picker("Look in", selection: $model.scope) {
                ForEach(Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            Button("Search tips", systemImage: "questionmark.circle") { help.toggle() }
                .labelStyle(.iconOnly).buttonStyle(.plain).popover(isPresented: $help) { tips }
        }.padding(16)
    }

    private var tips: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Find anything").font(.headline)
            Text("Type a few words, or quote a phrase. Names forgive small typos. Filters narrow it down.")
            Text("Ask").font(.subheadline.bold())
            Text("What notice period does the lease need?").font(.system(.body, design: .monospaced))
            Text("End with a question mark and press Return. A model on this Mac answers, and the sources are listed below.").foregroundStyle(.secondary)
            Text("Files").font(.subheadline.bold())
            Text("invoice ext:pdf\nreport in:~/Documents mtime:<7d\ntype:image size:>5mb\n'exact ^starts ends$ !without").font(.system(.body, design: .monospaced))
            Text("Mail").font(.subheadline.bold())
            Text("from:alex subject:\"lease renewal\"\nafter:2026-09-01 before:2026-10-01\nhas:attachment attachment:pdf").font(.system(.body, design: .monospaced))
            Text("A file filter leaves mail out, and a mail filter leaves files out. Return opens the selected result.").foregroundStyle(.secondary)
        }.textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(18).frame(width: 380)
    }

    // MARK: What is being searched

    private var sources: some View {
        HStack(spacing: 14) {
            if usesFiles {
                fileSource
                if files.started, let reading = files.reading { documentSource(reading) }
            }
            if usesMail { mailSource }
            Spacer(minLength: 0)
            if model.scope == .mail, mail.batch != nil {
                Toggle("Threads", isOn: $mail.grouped).toggleStyle(.checkbox)
                Picker("Sort", selection: $mail.newest) {
                    Text("Relevance").tag(false)
                    Text("Newest").tag(true)
                }.labelsHidden().frame(width: 112)
            }
        }.font(.callout).controlSize(.small).lineLimit(1).frame(minHeight: 22).padding(.horizontal, 14).padding(.vertical, 6)
    }

    @ViewBuilder private var fileSource: some View {
        if !files.started {
            Label("Files are not indexed", systemImage: "folder").foregroundStyle(.secondary)
            Button("Index this Mac") { model.startFiles() }
        } else if let progress = files.progress ?? files.names.progress {
            ProgressView().controlSize(.mini)
            Text("Listing files").help(progress)
        } else if files.inside.reply.unread > 0 {
            Label("Files · \(files.inside.reply.unread) still to read", systemImage: "folder").foregroundStyle(.secondary)
        } else {
            Label("Files on this Mac", systemImage: "folder").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func documentSource(_ reading: DocumentStatus) -> some View {
        if reading.busy {
            ProgressView().controlSize(.mini)
            Text(reading.unread > 0 ? "Reading PDFs · \(reading.unread) left" : "Reading scans · \(reading.scans) left").monospacedDigit()
        }
        Menu("Documents") {
            if reading.on {
                if let error = reading.error {
                    Text(error)
                    Button("Try again") { files.readDocuments() }
                }
                Text("PDFs and scans read: \(reading.read)")
                if reading.scans > 0, !reading.scanning { counted(reading.scans, "scan waits until this Mac is plugged in and idle", "scans wait until this Mac is plugged in and idle") }
                if reading.locked > 0 { counted(reading.locked, "needs a password", "need a password") }
                if reading.failed > 0 { Text("\(reading.failed) could not be read in full") }
                if reading.denied > 0 { Text("\(reading.denied) could not be opened") }
                if reading.away > 0 { counted(reading.away, "is only in iCloud", "are only in iCloud") }
                Divider()
                Button("Read waiting scans now") { files.readScansNow() }.disabled(reading.scans == 0 || reading.scanning)
                Button("Stop and delete their text…") { forgetting = true }
            } else {
                Button("Read PDFs and scans") { files.readDocuments() }
            }
        }.fixedSize().confirmationDialog("Stop reading PDFs and scans?", isPresented: $forgetting) {
            Button("Delete their text", role: .destructive) {
                declined = true
                files.forgetDocuments()
            }
        } message: {
            Text("The documents themselves stay. Reading them again later can take hours.")
        }
    }

    private func counted(_ count: Int, _ one: String, _ more: String) -> Text { Text("\(count) \(count == 1 ? one : more)") }

    private var offer: some View {
        HStack {
            Label("Search inside PDFs and scans too? They are read on this Mac, and a copy of their text is kept here.", systemImage: "doc.text.viewfinder")
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Not now") { declined = true }
            Button("Read them") { files.readDocuments() }
        }.font(.callout).controlSize(.small).padding(.horizontal, 14).padding(.vertical, 8)
    }

    @ViewBuilder private var mailSource: some View {
        if let batch = mail.batch {
            if mail.loading {
                ProgressView(value: batch.progress).frame(width: 70)
                Text("Reading mail \(batch.progress.formatted(.percent.precision(.fractionLength(0))))").monospacedDigit()
            }
            Label(mailSummary(batch), systemImage: "envelope").foregroundStyle(.secondary)
            Menu("Mail") {
                Button("Replace…") { mail.choose() }
                Button("Clear mail") { mail.clear() }
            }.fixedSize()
        } else if mail.loading {
            ProgressView().controlSize(.mini)
            Text("Reading mail")
        } else {
            Label("No mail added", systemImage: "envelope").foregroundStyle(.secondary)
            Button("Open exported mail…") { mail.choose() }
        }
    }

    private func mailSummary(_ batch: MailImport) -> String {
        var parts = [mail.demo ? "Sample mail" : "Mail imported \(batch.loaded.formatted(date: .omitted, time: .shortened))", "\(batch.count) messages"]
        if batch.missing > 0 { parts.append("\(batch.missing) without text") }
        if batch.skipped > 0 { parts.append("\(batch.skipped) skipped") }
        return parts.joined(separator: " · ")
    }

    private func asking(_ request: AgentRequest) -> some View {
        HStack {
            Label {
                Text(agents.waiting.count > 1 ? "\(agents.waiting.count) requests from agents are waiting for you." : "\(request.name) is asking for something from your files or mail.")
            } icon: { Image(systemName: "questionmark.circle.fill").foregroundStyle(.tint) }
            Spacer()
            Button("Review") {
                agents.page = .request(request.id)
                showAgents()
            }
        }.font(.callout).controlSize(.small).padding(.horizontal, 14).padding(.vertical, 8)
    }

    private var access: some View {
        HStack {
            Label("Protected folders are left out until Mac Search has Full Disk Access.", systemImage: "lock.shield")
            Spacer()
            Button("Open Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(url) }
            }
            Button("Check again") { model.restartFiles() }
        }.font(.callout).controlSize(.small).padding(.horizontal, 14).padding(.vertical, 8)
    }

    // MARK: Results

    @ViewBuilder private var content: some View {
        if let reply = model.reply {
            VStack(spacing: 0) {
                answered(reply)
                Divider()
                if model.rows.isEmpty { Spacer(minLength: 0) } else { split }
            }
        } else if !model.rows.isEmpty {
            split
        } else if !model.searched, let note = model.plan.note {
            ContentUnavailableView("These filters exclude each other", systemImage: "text.magnifyingglass", description: Text(note))
        } else if let problem = model.problem {
            ContentUnavailableView(problem, systemImage: "text.magnifyingglass")
        } else if model.scope == .mail, mail.batch == nil, !mail.loading {
            mailWelcome
        } else if usesFiles, !files.started, !model.searched || mail.batch == nil || model.scope != .all {
            welcome
        } else if !model.searched {
            ContentUnavailableView("Start typing", systemImage: "magnifyingglass", description: Text(hint))
        } else if Question.asks(model.query) {
            ContentUnavailableView("Press Return to ask", systemImage: "questionmark.bubble", description: Text("A model on this Mac answers from your files and mail."))
        } else if let progress = files.names.progress ?? files.inside.progress {
            ProgressView { Text("Listing the files on this Mac…"); Text(progress).font(.caption).foregroundStyle(.secondary) }
        } else if !model.finished {
            ContentUnavailableView("No matches yet", systemImage: "magnifyingglass", description: Text("Still looking. Matches appear here when they are found."))
        } else if usesFiles, files.inside.reply.partial || files.inside.reply.unread > 0 || files.names.reply.partial || files.documents.reply.partial {
            ContentUnavailableView("No matches in the files read", systemImage: "doc", description: Text("Not every file could be read in time. Add in: and a folder to search fewer files."))
        } else if usesFiles, model.scope != .names, let reading = files.reading, reading.unread + reading.scans > 0 {
            ContentUnavailableView("No matches yet", systemImage: "doc.text.viewfinder", description: Text("Some PDFs and scans are still to be read. The Documents menu says how many."))
        } else {
            ContentUnavailableView("No matches", systemImage: "magnifyingglass", description: Text("Try fewer words or remove a filter."))
        }
    }

    private var split: some View {
        HSplitView {
            results.frame(minWidth: 340, idealWidth: 380, maxWidth: 600)
            preview.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity).layoutPriority(1)
        }
    }

    private func answered(_ reply: AnswerState) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                switch reply {
                case .working(let step):
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        switch step {
                        case .looking: Text("Looking through your files and mail…")
                        case .reading(let count): Text("Reading \(count) \(count == 1 ? "source" : "sources")…")
                        }
                    }.foregroundStyle(.secondary)
                case .failed(let problem):
                    Label(problem, systemImage: "exclamationmark.circle")
                case .done(let answer, let unsearched):
                    Text(answer.text ?? "I can’t find the answer in what was searched.").font(.title3).textSelection(.enabled)
                    if let caution = answer.caution { Label(caution, systemImage: "exclamationmark.triangle").font(.callout) }
                    Group {
                        if answer.text != nil { Text("Written by \(answer.model) on this Mac. The words it rests on are in the sources below.") }
                        else if !answer.sources.isEmpty { Text("The closest matches are below.") }
                        if !unsearched.isEmpty { Text("Not searched: " + unsearched.joined(separator: ", ") + ".") }
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            Button("Close answer", systemImage: "xmark") { model.dismiss() }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
        }.padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var hint: String {
        switch model.scope {
        case .all where mail.batch == nil: "Finds files by name and by the text inside them. Open exported mail to search that too."
        case .all: "Finds files by name, text inside files, and mail, all at once."
        case .names: "Finds files and folders anywhere on this Mac."
        case .contents: "Finds text inside your files."
        case .mail: "Finds messages in the mail you opened."
        }
    }

    private var welcome: some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.text.magnifyingglass").font(.system(size: 42, weight: .light)).foregroundStyle(.tint)
            Text(model.scope == .all ? "Search your files and mail" : "Search your files").font(.title.bold())
            Text("Mac Search lists the files on this Mac and keeps the list current in the background.\nThe index stays on this Mac and can take several hundred megabytes.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(3)
            HStack {
                Button("Index this Mac") { model.startFiles() }.buttonStyle(.borderedProminent)
                if model.scope == .all, mail.batch == nil { Button("Try sample mail") { mail.load([]) } }
            }.controlSize(.large)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var mailWelcome: some View {
        VStack(spacing: 16) {
            Image(systemName: "envelope.open").font(.system(size: 42, weight: .light)).foregroundStyle(.tint)
            Text("Search your mail").font(.title.bold())
            Text("In Apple Mail, select a mailbox and choose Mailbox → Export Mailbox.\nOpen the exported .mbox here, or select individual .eml files.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(3)
            HStack {
                Button("Open exported mail…") { mail.choose() }.buttonStyle(.borderedProminent)
                Button("Try sample mail") { mail.load([]) }
            }.controlSize(.large)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var results: some View {
        ScrollViewReader { scroll in
            List(selection: Binding(get: { model.selected }, set: { model.choose($0) })) {
                ForEach(model.rows) { row in
                    Line {
                        switch row.item {
                        case .file(let hit): line(hit).onDrag { NSItemProvider(object: hit.url as NSURL) }
                        case .mail(let group): line(group)
                        }
                    }.tag(row.id)
                }
                if model.reply == nil, mail.results.shown < mail.results.messages {
                    if model.scope == .mail {
                        Text("Loading more…").font(.caption).foregroundStyle(.secondary).onAppear { mail.showMore() }
                            .id(mail.results.shown)
                    } else {
                        Button("All \(mail.results.messages) matching messages…") { model.scope = .mail }.buttonStyle(.link).font(.callout)
                    }
                }
            }
            .listStyle(.sidebar).scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: String.self) { ids in
                if let row = model.rows.first(where: { ids.contains($0.id) }) { actions(row) }
            } primaryAction: { ids in
                if let row = model.rows.first(where: { ids.contains($0.id) }) { model.open(row) }
            }
            .onChange(of: model.selected) { _, id in if let id { scroll.scrollTo(id) } }
            .onAppear { if let id = model.selected { scroll.scrollTo(id) } }
            .id(model.edition)
        }
    }

    /// Where a match is in a document. A picture has only the one page.
    private func place(_ line: FileHit.Line, _ hit: FileHit) -> String? {
        guard let page = line.page, ["pdf", "tif", "tiff"].contains(hit.url.pathExtension.lowercased()) else { return nil }
        return "Page \(page)"
    }

    /// The text from just before the first match, so that a narrow row still shows it.
    private func near(_ text: String) -> String {
        guard let found = (model.marks ?? [model.plan.terms.joined(separator: " ")] + model.plan.terms).lazy.compactMap({ Highlight.range(of: $0, in: text) }).first,
              text.distance(from: text.startIndex, to: found.lowerBound) > 12 else { return text }
        let early = text.index(found.lowerBound, offsetBy: -12)
        let start = text[early..<found.lowerBound].firstIndex(of: " ").map { text.index(after: $0) } ?? found.lowerBound
        return "…" + text[start...]
    }

    private func line(_ hit: FileHit) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: hit.path)).resizable().frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                marked(hit.name).fontWeight(.medium)
                if let line = hit.lines.first {
                    HStack(spacing: 5) {
                        if let page = place(line, hit) { Text(page).foregroundStyle(.secondary).layoutPriority(1) }
                        marked(near(line.text.trimmingCharacters(in: .whitespaces)))
                    }.font(.callout)
                }
                Text(hit.folder).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
            }.lineLimit(1)
        }.padding(.vertical, 3)
    }

    @ViewBuilder private func line(_ group: ResultGroup) -> some View {
        if let letter = group.letters.first {
            HStack(spacing: 8) {
                Image(systemName: "envelope.fill").font(.system(size: 17)).foregroundStyle(.tint).frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        marked(letter.subject).fontWeight(.medium)
                        if group.letters.count > 1 {
                            Text("\(group.letters.count)").font(.caption).foregroundStyle(.secondary)
                                .padding(.horizontal, 5).background(.quaternary, in: Capsule()).help("\(group.letters.count) matching messages")
                        }
                        Spacer(minLength: 0)
                        if !letter.attachments.isEmpty { Image(systemName: "paperclip").font(.caption).foregroundStyle(.secondary) }
                    }
                    marked(letter.snippet).font(.callout)
                    HStack {
                        marked(letter.senderName)
                        Spacer(minLength: 4)
                        if let date = letter.sent { Text(date.formatted(.dateTime.day().month(.abbreviated).year(.twoDigits))) }
                    }.font(.caption).foregroundStyle(.secondary)
                }.lineLimit(1)
            }.padding(.vertical, 3)
        }
    }

    @ViewBuilder private func actions(_ row: Row) -> some View {
        switch row.item {
        case .file(let hit):
            Button("Open") { model.open(row) }
            Button("Show in Finder") { model.reveal(hit) }
            Button("Copy path") { model.copyPath(hit) }
            if !hit.isFolder {
                Button("History") {
                    model.choose(row.id)
                    model.follow(.file(hit.path), name: hit.name)
                }.help("Who sent this, where its copies are and which one is final")
            }
        case .mail:
            Button("Open in Mail") { model.open(row) }
        }
    }

    // MARK: Preview

    @ViewBuilder private var preview: some View {
        if let trace = model.trace {
            HistoryView(model: model, trace: trace)
        } else if let row = model.row {
            ScrollView {
                Group {
                    switch row.item {
                    case .file(let hit): about(hit, row)
                    case .mail(let group):
                        LazyVStack(alignment: .leading, spacing: 24) {
                            ForEach(group.letters) { letter in
                                if letter.id != group.letters.first?.id { Divider() }
                                about(letter)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(18)
            }.id(row.id)
        } else {
            Text("Select a result").foregroundStyle(.secondary)
        }
    }

    private func about(_ hit: FileHit, _ row: Row) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: hit.path)).resizable().frame(width: 64, height: 64)
            marked(hit.name).font(.title2.bold())
            Text((hit.path as NSString).abbreviatingWithTildeInPath).foregroundStyle(.secondary)
            HStack {
                if !hit.isFolder, let size = hit.size { Text(size.formatted(.byteCount(style: .file))) }
                if let date = hit.modified { Text("Modified \(date.formatted(date: .abbreviated, time: .shortened))") }
            }.font(.caption).foregroundStyle(.secondary)
            HStack { actions(row) }
            if !hit.lines.isEmpty {
                Divider()
                ForEach(hit.lines, id: \.number) { line in
                    HStack(alignment: .firstTextBaseline) {
                        if let page = place(line, hit) { Text(page).foregroundStyle(.secondary).fixedSize() }
                        else if line.page == nil { Text("\(line.number)").foregroundStyle(.secondary) }
                        marked(line.text)
                    }.font(line.page == nil ? .system(.callout, design: .monospaced) : .callout)
                }
            }
        }
    }

    private func about(_ letter: Letter) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            marked(letter.subject).font(.title2.bold())
            marked(letter.from).fontWeight(.medium)
            if !letter.to.isEmpty { marked("To  " + letter.to).foregroundStyle(.secondary) }
            HStack {
                Label(letter.mailbox, systemImage: "tray")
                Spacer()
                if let sent = letter.sent { Text(sent.formatted(date: .abbreviated, time: .shortened)) }
            }.font(.caption).foregroundStyle(.secondary)
            if let url = letter.mailURL, !mail.demo {
                Button("Open in Mail", systemImage: "arrow.up.forward.app") { mail.openMail(url) }
            }
            Divider()
            if !letter.attachments.isEmpty {
                ForEach(Array(letter.attachments.enumerated()), id: \.offset) { index, name in
                    HStack {
                        Label { marked(name) } icon: { Image(systemName: "paperclip") }.foregroundStyle(.secondary)
                        Button("History") { model.follow(.attachment(letter.id, index), name: name) }.controlSize(.small)
                            .help("Who sent this, where its copies are and which one is final")
                    }
                }
            }
            marked(letter.body.isEmpty ? "No message text available." : letter.preview).lineSpacing(4)
            if letter.shortened { Text("Preview shortened").foregroundStyle(.secondary) }
        }
    }

    private func marked(_ value: String) -> Text {
        var result = AttributedString(value)
        for word in (model.marks ?? (mail.terms.isEmpty ? model.plan.terms : mail.terms)).prefix(12) {
            if let found = Highlight.range(of: word, in: value), let range = Range(found, in: result) {
                result[range].backgroundColor = Color.orange.opacity(0.32)
            }
        }
        return Text(result)
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if let notice = model.notice {
                Label(notice, systemImage: "exclamationmark.triangle").font(.caption).lineLimit(1)
            } else if model.reply == nil, Question.asks(model.query) {
                Label("Press Return to ask this question", systemImage: "questionmark.bubble").foregroundStyle(.secondary).font(.caption)
            } else if model.searched, let note = model.plan.note {
                Label(note, systemImage: "info.circle").foregroundStyle(.secondary).font(.caption)
            } else {
                Label("Files and mail stay on this Mac", systemImage: "lock").foregroundStyle(.secondary).font(.caption)
            }
            Spacer()
            if !model.rows.isEmpty { Text(count).foregroundStyle(.secondary) }
            Button("Agents") { showAgents() }.help("What AI agents may see")
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }.controlSize(.small).padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var count: String {
        if case .done(let answer, _)? = model.reply, answer.text == nil { return "\(model.rows.count) close \(model.rows.count == 1 ? "match" : "matches")" }
        if model.reply != nil { return "\(model.rows.count) \(model.rows.count == 1 ? "source" : "sources")" }
        func counted(_ count: Int, _ one: String, more: Bool) -> String { "\(count)\(more ? "+" : "") \(one)\(count == 1 && !more ? "" : "s")" }
        var parts: [String] = []
        let found = model.rows.count { if case .file = $0.item { true } else { false } }
        let more = [files.names.reply, files.inside.reply, files.documents.reply].contains { $0.hits.count == FileRequest.limit || ($0.partial && !$0.hits.isEmpty) }
        if found > 0 { parts.append(counted(found, "file", more: more)) }
        if mail.results.messages > 0 {
            parts.append(mail.grouped || model.scope == .all ? counted(mail.results.threads, "conversation", more: false) : counted(mail.results.messages, "message", more: false))
        }
        return parts.joined(separator: " · ")
    }
}

/// A row of the list, built when it comes into view. Without a view of their own, all rows are built for every change, icons too.
private struct Line<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { HStack(spacing: 0) { content() } }
}
