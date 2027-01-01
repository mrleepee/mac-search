import SwiftUI

/// The Agents window: what agents ask for, who they are, and what they were given.
struct AgentView: View {
    @ObservedObject var model: AgentModel
    @State private var name = ""
    @State private var leaving: Agent?

    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 200, idealWidth: 230, maxWidth: 320)
            VStack(spacing: 0) {
                if let error = model.error {
                    HStack {
                        Label(error, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Try again") { model.serve() }
                    }.font(.callout).controlSize(.small).padding(.horizontal, 14).padding(.vertical, 8)
                    Divider()
                }
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.frame(minWidth: 560, maxWidth: .infinity, maxHeight: .infinity).layoutPriority(1)
        }.frame(minWidth: 800, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity)
    }

    private var sidebar: some View {
        List(selection: $model.page) {
            Section("Requests") {
                if model.view.requests.isEmpty { Text("None waiting").foregroundStyle(.secondary) }
                ForEach(model.view.requests) { request in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(request.name).fontWeight(.medium)
                            Spacer()
                            Text(Self.left(request.left)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                        Text(request.state == .approved ? "Approved, not collected yet" : request.question).font(.callout).foregroundStyle(.secondary)
                    }.lineLimit(1).padding(.vertical, 2).tag(AgentModel.Page.request(request.id))
                }
            }
            Section {
                Label("Agents", systemImage: "person.2").tag(AgentModel.Page.agents)
                Label("History", systemImage: "clock").tag(AgentModel.Page.history)
            }
        }.listStyle(.sidebar)
    }

    static func left(_ seconds: TimeInterval) -> String {
        let seconds = Int(seconds.rounded(.up))
        return "\(seconds / 60):" + (seconds % 60 < 10 ? "0" : "") + "\(seconds % 60)"
    }

    @ViewBuilder private var detail: some View {
        switch model.page {
        case .request:
            if let request = model.request {
                RequestView(model: model, review: model.review(request), request: request).id(request.id)
            } else {
                ContentUnavailableView("This request has closed", systemImage: "checkmark.circle", description: Text("The history says what became of it."))
            }
        case .history: history
        case .agents, nil: agents
        }
    }

    // MARK: Agents

    private var agents: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Agents that may ask").font(.title2.bold())
                Text("An AI agent can send you a question here. It gets nothing unless you approve it, and then only the lines you pick, once.")
                    .foregroundStyle(.secondary)
                if let fresh = model.fresh { setup(fresh.agent, fresh.key) }
                HStack {
                    TextField("Name, such as Code assistant", text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: 300).onSubmit(add)
                    Button("Add agent", action: add).disabled(name.trimmed.isEmpty)
                }
                ForEach(model.view.agents) { agent in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(agent.name).fontWeight(.medium)
                            Text("Added \(agent.added.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove…") { leaving = agent }
                    }.padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("What this does not cover").font(.headline)
                    Text("An agent that can already open files on this Mac can still do that. So can one that uses fsearch’s own search server, fsearch mcp, which never asks. What you approve may be passed on to the company that runs the agent, and cannot be called back.")
                }.font(.callout).foregroundStyle(.secondary)
            }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: 640, alignment: .leading).padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }.confirmationDialog("Remove \(leaving?.name ?? "this agent")?", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }), presenting: leaving) { agent in
            Button("Remove", role: .destructive) { model.remove(agent) }
        } message: { _ in Text("Its key stops working and its requests close.") }
    }

    private func add() {
        guard !name.trimmed.isEmpty else { return }
        model.add(name)
        name = ""
    }

    private func setup(_ agent: Agent, _ key: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Connect \(agent.name)").font(.headline)
            Text("Put this in the agent’s MCP settings. It holds the agent’s key, which is shown only now. Give each agent its own.")
            Text(AgentModel.file(key, engine: AgentModel.engine)).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading).background(.background, in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("Copy settings") { model.copy(AgentModel.file(key, engine: AgentModel.engine)) }
                Button("Copy command for Claude Code") { model.copy(AgentModel.command(key, engine: AgentModel.engine)) }
                Spacer()
                Button("Done") { model.closeKey() }
            }
        }.font(.callout).padding(14).background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: History

    private var history: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading) {
                    Text("History").font(.title2.bold())
                    Text("Kept for 30 days on this Mac, without the questions or what was sent.").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Clear") { model.clearHistory() }.disabled(model.view.history.isEmpty)
            }.padding(20)
            Divider()
            if model.view.history.isEmpty {
                ContentUnavailableView("Nothing yet", systemImage: "clock")
            } else {
                List(model.view.history) { record in
                    HStack {
                        Image(systemName: record.outcome == .sent ? "paperplane.fill" : "minus.circle").foregroundStyle(record.outcome == .sent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)).frame(width: 22)
                        Text(record.name).fontWeight(.medium)
                        Text(Self.says(record)).foregroundStyle(.secondary)
                        Spacer()
                        Text(record.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    static func says(_ record: AgentRecord) -> String {
        switch record.outcome {
        case .sent: "was sent \(record.bytes.formatted(.byteCount(style: .file))) from \(record.sources) \(record.sources == 1 ? "source" : "sources")"
        case .declined: "was declined"
        case .unanswered: "got no answer in time"
        case .left: "disconnected before you decided"
        case .uncollected: "did not collect what you approved"
        case .changed: "was sent nothing, because a file changed after you approved it"
        case .withdrawn: "was sent nothing, because the approval was taken back"
        case .removed: "was removed"
        }
    }
}

/// One request: the question, what was found, and exactly what would be sent.
private struct RequestView: View {
    @ObservedObject var model: AgentModel
    @ObservedObject var review: AgentReview
    let request: AgentRequest

    var body: some View {
        VStack(spacing: 0) {
            asked
            Divider()
            if request.state == .approved {
                VStack(spacing: 14) {
                    ProgressView()
                    Text("Approved. Waiting for \(request.name) to collect it.").font(.title3)
                    Text("It can be collected once, for \(AgentView.left(request.left)) more.").monospacedDigit().foregroundStyle(.secondary)
                    Button("Take it back") { model.decline(request) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    found.frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                    outgoing.frame(minWidth: 250, idealWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                }
                Divider()
                footer
            }
        }.task { if review.findings.sources.isEmpty, !review.looking, review.problem == nil { review.look() } }
    }

    private var asked: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(request.name) asks").foregroundStyle(.secondary)
                Spacer()
                if request.state == .waiting { Text("Closes in \(AgentView.left(request.left))").monospacedDigit().foregroundStyle(.secondary) }
            }.font(.callout)
            // Verbatim: an agent wrote it, so nothing in it may act as a link or as formatting.
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: request.question).font(.title3.bold())
                    if !request.reason.isEmpty { Text(verbatim: "Its reason: " + request.reason).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(maxHeight: 90).fixedSize(horizontal: false, vertical: true)
        }.padding(.horizontal, 16).padding(.vertical, 12)
    }

    // MARK: What was found

    private var found: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                TextField("Look for other words", text: $review.words).textFieldStyle(.roundedBorder).onSubmit { review.look() }
                Button("Look") { review.look() }
                if review.looking { ProgressView().controlSize(.small) }
            }.padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if let problem = review.problem { Label(problem, systemImage: "exclamationmark.circle") }
                    else if review.findings.sources.isEmpty {
                        Text(review.looking ? "Looking through your files and mail…" : "Nothing was found. Try the words the document would use.").foregroundStyle(.secondary)
                    } else {
                        Text("Tick the lines to share. Then click any word in them to hide it everywhere.").font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(review.findings.sources) { source in sourceView(source) }
                    notes.font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
        }
    }

    private func counted(_ count: Int, _ one: String, _ more: String) -> String { "\(count) \(count == 1 ? one : more)" }

    @ViewBuilder private var notes: some View {
        let findings = review.findings
        if findings.withheld > 0 { Text(counted(findings.withheld, "source was left out because it looks like it is", "sources were left out because they look like they are") + " for passwords or keys.") }
        if findings.changed > 0 { Text(counted(findings.changed, "source was left out because it", "sources were left out because they") + " changed since being read.") }
        if !findings.gaps.isEmpty { Text("Not searched: " + findings.gaps.joined(separator: ", ") + ".") }
    }

    private func sourceView(_ source: Source) -> some View {
        let wide = review.wide.contains(source.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: source.label).fontWeight(.semibold)
                    Text(verbatim: source.place).font(.caption).foregroundStyle(.secondary)
                }.lineLimit(2)
                Spacer()
                if source.lines.contains(where: { !$0.near }) {
                    Button(wide ? "Show less" : "Show more") { if wide { review.wide.remove(source.id) } else { review.wide.insert(source.id) } }.buttonStyle(.link)
                }
            }
            ForEach(source.lines.filter { wide || $0.near || review.picks.lines.contains(.init(source: source.id, line: $0.id)) }) { line in
                row(line, source)
            }
            if source.nameless { Text("Its name looks like it holds a password or key, so it can’t be told.").font(.caption).foregroundStyle(.secondary) }
            else { Toggle("Tell \(request.name) where this is from", isOn: Binding(get: { review.picks.named.contains(source.id) },
                set: { if $0 { review.picks.named.insert(source.id) } else { review.picks.named.remove(source.id) } }))
                .toggleStyle(.checkbox).font(.callout).foregroundStyle(.secondary) }
        }
    }

    private func row(_ line: Source.Line, _ source: Source) -> some View {
        let picked = review.picks.lines.contains(.init(source: source.id, line: line.id))
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Toggle("Share this line", isOn: Binding(get: { picked }, set: { _ in review.picks.toggle(line, in: source) }))
                .toggleStyle(.checkbox).labelsHidden().disabled(line.secret)
            if line.secret {
                VStack(alignment: .leading) {
                    Text(verbatim: line.text).foregroundStyle(.secondary)
                    Label("Looks like a password or key, so it can’t be shared", systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                }
            } else if picked {
                Flow {
                    ForEach(Array(line.text.split(separator: " ").map(String.init).enumerated()), id: \.offset) { _, word in
                        let hidden = review.picks.hides(word)
                        Button { review.picks.toggle(word: word) } label: {
                            Text(verbatim: word).strikethrough(hidden).foregroundStyle(hidden ? .secondary : .primary)
                                .background(hidden ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.tint.opacity(0.12)), in: RoundedRectangle(cornerRadius: 3))
                        }.buttonStyle(.plain).help(hidden ? "Show this word again" : "Hide this word everywhere")
                    }
                }
            } else {
                Text(verbatim: line.text).onTapGesture { review.picks.toggle(line, in: source) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: What goes out

    private var outgoing: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Exactly what \(request.name) will get").font(.headline).padding(12)
            Divider()
            ScrollView {
                if let text = review.text {
                    Text(verbatim: text).font(.system(.callout, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(14)
                } else {
                    Text("Nothing yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
            }
        }.background(.quaternary.opacity(0.35))
    }

    private var footer: some View {
        let shown = review.text
        return HStack {
            if !review.fits { Label("Too long to approve at once. Pick fewer lines.", systemImage: "exclamationmark.triangle") }
            else { Text("It can be collected once. If you decline, \(request.name) is not told that anything was found.").foregroundStyle(.secondary) }
            Spacer()
            Button("Decline") { model.decline(request) }
            // Not the Return key, so that nobody approves while typing.
            Button("Approve and send") { model.approve(request, shown: shown) }.buttonStyle(.borderedProminent).disabled(shown == nil || !review.fits)
        }.font(.callout).padding(.horizontal, 16).padding(.vertical, 12)
    }
}

/// Words side by side, going on below when a line is full.
private struct Flow: Layout {
    private let space = CGSize(width: 4, height: 3)

    private func places(_ width: CGFloat, _ views: Subviews) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = [], at = CGPoint.zero, tall: CGFloat = 0, wide: CGFloat = 0
        for view in views {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if at.x > 0, at.x + size.width > width {
                at = CGPoint(x: 0, y: at.y + tall + space.height)
                tall = 0
            }
            points.append(at)
            wide = max(wide, at.x + size.width)
            at.x += size.width + space.width
            tall = max(tall, size.height)
        }
        return (points, CGSize(width: wide, height: at.y + tall))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { places(proposal.width ?? .infinity, subviews).size }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, point) in zip(subviews, places(bounds.width, subviews).points) {
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }
}

/// The menu bar icon, which says when an agent is waiting.
struct MenuIcon: View {
    @ObservedObject var agents: AgentModel
    var body: some View {
        Image(systemName: agents.waiting.isEmpty ? "magnifyingglass.circle.fill" : "questionmark.circle.fill")
            .accessibilityLabel(agents.waiting.isEmpty ? "Mac Search" : "Mac Search, an agent is asking")
    }
}
