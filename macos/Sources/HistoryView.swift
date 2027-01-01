import SwiftUI

/// The life of one document: which version is final, what happened to it, and where it is now.
struct HistoryView: View {
    @ObservedObject var model: SearchModel
    let trace: Trace

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Back", systemImage: "chevron.left") { model.closeHistory() }.keyboardShortcut("[", modifiers: .command)
                Text("History of \(trace.name)").fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }.padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            switch trace.state {
            case .working:
                ProgressView { Text("Comparing copies in your files and mail…") }.frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let problem):
                ContentUnavailableView(problem, systemImage: "exclamationmark.circle")
            case .done(let history):
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        verdict(history)
                        events(history)
                        ForEach(history.versions.reversed()) { version in places(version, history) }
                        if !history.maybe.isEmpty { maybe(history) }
                        foot(history)
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(18)
                }
            }
        }
    }

    private func verdict(_ history: DocumentHistory) -> some View {
        let (title, icon, reasons): (String, String, [String]) = switch history.verdict {
        case .same:
            (history.versions[0].copies.count + history.versions[0].sendings.count > 1 ? "Every copy found is the same" : "No other copy was found", "equal.circle", [])
        case .likely(let pick, let reasons): ("Probably final: \(history.versions[pick].label)", "checkmark.seal", reasons)
        case .unclear(let reasons): ("No version is clearly final", "questionmark.circle", reasons)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.bold())
                ForEach(reasons, id: \.self) { Text($0).foregroundStyle(.secondary) }
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func events(_ history: DocumentHistory) -> some View {
        let events = history.events
        if !events.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("What happened").font(.headline)
                ForEach(events) { event in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: icon(event.kind)).foregroundStyle(.secondary).frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(event.title)
                            Text(event.detail).font(.callout).foregroundStyle(.secondary)
                            Text(stamp(event, history)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    private func icon(_ kind: DocumentHistory.Event.Kind) -> String {
        switch kind {
        case .sent: "paperplane"
        case .saved: "square.and.arrow.down"
        case .changed: "pencil"
        }
    }

    private func stamp(_ event: DocumentHistory.Event, _ history: DocumentHistory) -> String {
        let date = event.date.formatted(date: .abbreviated, time: .shortened)
        guard history.versions.count > 1 else { return date }
        let final = if case .likely(event.version, _) = history.verdict { ", probably final" } else { "" }
        return "\(date) · version \(event.version + 1) of \(history.versions.count)\(final)"
    }

    private func places(_ version: DocumentHistory.Version, _ history: DocumentHistory) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if history.versions.count > 1 {
                Text("Version \(version.id + 1) of \(history.versions.count): \(version.label)").font(.headline)
                if version.id == history.asked { Text("The one you asked about").font(.caption).foregroundStyle(.secondary) }
            } else { Text("Where it is").font(.headline) }
            lines(version)
        }.fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func lines(_ version: DocumentHistory.Version) -> some View {
        ForEach(version.copies) { copy in
            HStack(spacing: 8) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: copy.path)).resizable().frame(width: 20, height: 20)
                line(copy.name, copy.hit.folder)
                Button("Open") { model.open(copy.hit) }
                Button("Show in Finder") { model.reveal(copy.hit) }
            }.controlSize(.small)
        }
        ForEach(version.sendings) { sending in
            HStack(spacing: 8) {
                Image(systemName: "envelope").foregroundStyle(.secondary).frame(width: 20, height: 20)
                line(sending.name, "In “\(sending.letter.subject)” from \(sending.letter.senderName)")
                if sending.letter.mailURL != nil, !model.mail.demo { Button("Open in Mail") { model.open(sending.letter) } }
            }.controlSize(.small)
        }
    }

    private func line(_ name: String, _ place: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name)
            Text(place).font(.caption).foregroundStyle(.secondary)
        }.lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func maybe(_ history: DocumentHistory) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("May belong to it").font(.headline)
            ForEach(history.maybe.prefix(20)) { maybe in
                Text(maybe.shared.map { "In the same conversation, with \($0.formatted(.percent.precision(.fractionLength(0)))) of the wording" } ?? "A similar name, but the wording could not be read to compare it")
                    .font(.caption).foregroundStyle(.secondary)
                lines(maybe.version)
            }
            if history.maybe.count > 20 { Text("And \(history.maybe.count - 20) more").foregroundStyle(.secondary) }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func foot(_ history: DocumentHistory) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if history.others > 0 {
                Text(history.others == 1 ? "1 document with a similar name says something else, so it was left out." : "\(history.others) documents with similar names say something else, so they were left out.")
            }
            Text("Copies that were moved off this Mac or deleted do not show, and dates are those of the files.")
            if !history.gaps.isEmpty { Text("Not looked at: " + history.gaps.joined(separator: ", ") + ".") }
        }.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
