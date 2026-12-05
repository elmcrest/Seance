import AppKit
import SeanceCore
import SwiftUI

struct NewTabPicker: View {
    let providers: [String: any AgentSessionProvider]
    let attachments: SessionAttachments
    let onNewTerminal: (() -> Void)?
    let onResume: (AgentSession, SessionLaunch) -> Void
    var onCancel: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var sessions: [AgentSession] = []
    @State private var query = ""
    @State private var selection = Choice.terminal
    @State private var loading = true
    @State private var loadAttempt = 0
    @State private var discoveryError: String?
    @State private var resumeError: String?

    @State private var requestedQuery: String?
    @State private var contentMatches: Set<SessionKey> = []
    @State private var searchStatus: String?

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private enum Choice: Hashable {
        case terminal
        case searchContents
        case session(SessionKey)
    }

    private var matches: [AgentSession] {
        sessions.filter { session in
            !attachments.hasRow(for: session.id) && (
                term.isEmpty || (requestedQuery == term && contentMatches.contains(session.id)) || session.title.localizedStandardContains(term)
                    || session.directory.path.localizedStandardContains(term)
                    || session.id.sessionID.localizedStandardContains(term)
                    || ProviderMark.name(for: session.id.providerID).localizedStandardContains(term)
            )
        }
    }

    var body: some View {
        let visible = matches
        let showSearch = !term.isEmpty && !loading && requestedQuery != term
        let choices = (onNewTerminal == nil ? [] : [Choice.terminal]) + visible.map { Choice.session($0.id) } + (showSearch ? [.searchContents] : [])
        VStack(spacing: 0) {
            PickerSearchField(query: $query, move: { offset in
                guard !choices.isEmpty else { return }
                let current = choices.firstIndex(of: selection) ?? 0
                selection = choices[min(max(current + offset, 0), choices.count - 1)]
            }, submit: { choose(selection) }, cancel: {
                if let onCancel { onCancel() } else { dismiss() }
            })
            .frame(height: 26)
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if onNewTerminal != nil { row(.terminal, title: "New terminal", detail: nil) }
                        if onNewTerminal == nil, !loading, visible.isEmpty, term.isEmpty, discoveryError == nil {
                            Text("No conversations available to resume.")
                                .foregroundStyle(.secondary)
                                .padding(8)
                        }
                        ForEach(visible) { session in
                            row(.session(session.id), title: session.title, detail: session.directory.path, session: session)
                                .help(timestampHelp(for: session))
                        }
                        if showSearch {
                            row(.searchContents, title: "Search conversation contents", detail: "Read local message history for more matches")
                        }
                    }
                    .padding(6)
                }
                .onChange(of: selection) { _, current in proxy.scrollTo(current) }
            }
            if loading { ProgressView().controlSize(.small).padding(8) }
            if let searchStatus { Text(searchStatus).font(.caption).foregroundStyle(.secondary).padding(6) }
            if let resumeError {
                Text(resumeError)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
            }
            if let discoveryError {
                HStack {
                    Text(discoveryError)
                    Button("Retry") { loadAttempt += 1 }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
        }
        .frame(width: 500, height: 320)
        .onChange(of: query) { _, value in
            resumeError = nil
            requestedQuery = nil
            contentMatches.removeAll()
            searchStatus = nil
            selectFirstMatch(for: value)
        }
        .onChange(of: choices) { _, current in
            if !current.contains(selection) { selection = current.first ?? .terminal }
        }
        .task(id: requestedQuery) {
            guard let requestedQuery else { return }
            await searchContents(for: requestedQuery)
        }
        .task(id: loadAttempt) {
            loading = true
            discoveryError = nil
            resumeError = nil
            sessions.removeAll()
            requestedQuery = nil
            contentMatches.removeAll()
            searchStatus = nil
            await withTaskGroup(of: (String, Result<[AgentSession], Error>).self) { group in
                for (id, provider) in providers {
                    group.addTask {
                        do { return (id, .success(try await provider.listSessions())) }
                        catch { return (id, .failure(error)) }
                    }
                }
                for await (id, result) in group {
                    guard !Task.isCancelled else { return }
                    switch result {
                    case .success(let found):
                        sessions.append(contentsOf: found)
                        sessions.sort {
                            if $0.modifiedAt != $1.modifiedAt { return $0.modifiedAt > $1.modifiedAt }
                            if $0.id.providerID != $1.id.providerID { return $0.id.providerID < $1.id.providerID }
                            return $0.id.sessionID < $1.id.sessionID
                        }
                        if selection == .terminal { selectFirstMatch(for: query) }
                    case .failure(let error):
                        discoveryError = "Couldn’t read " + ProviderMark.name(for: id) + " sessions. " + error.localizedDescription
                    }
                }
            }
            guard !Task.isCancelled else { return }
            loading = false
            if selection == .terminal { selectFirstMatch(for: query) }
        }
    }

    private func selectFirstMatch(for text: String) {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferConversation = onNewTerminal == nil || (!term.isEmpty && !"New terminal".localizedStandardContains(term))
        if preferConversation, let first = matches.first {
            selection = .session(first.id)
        } else if preferConversation, !loading, !term.isEmpty, requestedQuery == nil {
            selection = .searchContents
        } else {
            selection = .terminal
        }
    }

    private func searchContents(for term: String) async {
        let scanner = ConversationSearch()
        let alreadyVisible = Set(matches.map(\.id))
        let candidates = sessions.filter { !alreadyVisible.contains($0.id) && !attachments.hasRow(for: $0.id) }
        var unreadable = 0
        for (index, session) in candidates.enumerated() {
            guard !Task.isCancelled, requestedQuery == term else { return }
            searchStatus = "Searching conversation contents… \(index + 1) of \(candidates.count)"
            do {
                let found = try await scanner.contains(term, in: session)
                guard !Task.isCancelled, requestedQuery == term else { return }
                if found {
                    contentMatches.insert(session.id)
                    if contentMatches.count == 1, selection == .terminal { selection = .session(session.id) }
                }
            } catch is CancellationError { return }
            catch { unreadable += 1 }
        }
        guard !Task.isCancelled, requestedQuery == term else { return }
        let count = contentMatches.count
        searchStatus = (count == 0 ? "No additional matches." : "\(count) additional \(count == 1 ? "match" : "matches").")
            + (unreadable == 0 ? "" : " Couldn’t fully read \(unreadable) \(unreadable == 1 ? "session" : "sessions").")
    }

    private func row(_ choice: Choice, title: String, detail: String?, session: AgentSession? = nil) -> some View {
        Button { choose(choice) } label: {
            HStack(spacing: 10) {
                switch choice {
                case .terminal:
                    Image(systemName: "terminal").foregroundStyle(.secondary).frame(width: 20)
                case .searchContents:
                    Image(systemName: "text.magnifyingglass").foregroundStyle(.secondary).frame(width: 20)
                case .session(let key):
                    ProviderMark(provider: key.providerID).frame(width: 20)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).lineLimit(1)
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    if let session { timestamps(for: session) }
                }
                Spacer()
                if case .session(let key) = choice {
                    Text(ProviderMark.name(for: key.providerID))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(8)
            .background(choice == selection ? Color.accentColor.opacity(0.18) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(choice == selection ? .isSelected : [])
        .id(choice)
    }

    private func timestampHelp(for session: AgentSession) -> String {
        let exactModified = session.modifiedAt.formatted(date: .long, time: .standard)
        let exactCreated = session.createdAt.map { "Created " + $0.formatted(date: .long, time: .standard) }
        return [exactCreated, "Last modified " + exactModified].compactMap { $0 }.joined(separator: "\n")
    }

    private func timestamps(for session: AgentSession) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            HStack(spacing: 6) {
                if let created = session.createdAt {
                    Text("Created \(created, format: .dateTime.month(.abbreviated).day().year())")
                    Text("·").accessibilityHidden(true)
                }
                Text("Modified \(session.modifiedAt.formatted(.relative(presentation: .numeric)))")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private func choose(_ choice: Choice) {
        switch choice {
        case .terminal:
            onNewTerminal?()
        case .searchContents:
            guard !term.isEmpty, !loading, requestedQuery != term else { return }
            requestedQuery = term
            selection = .terminal
        case .session(let key):
            guard let session = matches.first(where: { $0.id == key }), let provider = providers[key.providerID] else { return }
            do {
                onResume(session, try provider.launch(for: session))
            } catch {
                resumeError = "Couldn’t resume this session. " + error.localizedDescription
            }
        }
    }
}

private struct PickerSearchField: NSViewRepresentable {
    @Binding var query: String
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = InitialFocusSearchField()
        field.placeholderString = "Search sessions"
        field.setAccessibilityLabel("Search sessions")
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != query { field.stringValue = query }
    }

    final class InitialFocusSearchField: NSSearchField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.initialFirstResponder = self
            window?.makeFirstResponder(self)
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: PickerSearchField

        init(_ parent: PickerSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField {
                parent.query = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
            default: return false
            }
            return true
        }
    }
}
