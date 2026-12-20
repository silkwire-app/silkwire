import Combine
import SwiftUI

/// Which saved notes Settings › Memory shows for one Project: newest first, optionally
/// narrowed by a search, and only the first `limit` of them. It only reads; it never
/// changes, drops or reorders what is saved.
enum MemoryNoteList {
    static let pageSize = 20
    struct Page: Equatable {
        let shown: [MemoryNote]
        let matching: Int
        let total: Int
        var hasMore: Bool { shown.count < matching }
    }
    /// Newest first, the order the screen has always used.
    static func newestFirst(_ notes: [MemoryNote]) -> [MemoryNote] { notes.sorted { $0.createdAt > $1.createdAt } }
    /// `sorted` must already be newest first. Search matches the note's words, kind, statement,
    /// author and private-room title, ignoring case and accents; words may appear in any order.
    static func page(_ sorted: [MemoryNote], query: String, limit: Int, author: (String) -> String, roomTitle: (UUID) -> String?) -> Page {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return Page(shown: Array(sorted.prefix(max(0, limit))), matching: sorted.count, total: sorted.count) }
        let matches = sorted.filter { note in
            let haystack = [note.text, note.kind, note.statement.label, author(note.author), note.privateRoom.flatMap(roomTitle) ?? ""].joined(separator: " ")
            return terms.allSatisfy { haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
        return Page(shown: Array(matches.prefix(max(0, limit))), matching: matches.count, total: sorted.count)
    }
}

/// What Settings › Memory draws, copied out of the store. The screen watches this instead of
/// the whole store: the store changes on every streamed reply and every typing pause, and the
/// Settings window keeps its view alive after it closes, so a screen watching the store
/// redrew every saved note many times a second, even closed (the Nov 17 Memory freeze).
/// It republishes only when something on this screen would actually change.
@MainActor final class TeamMemorySettingsModel: ObservableObject {
    struct ProjectNotes: Equatable, Identifiable {
        let id: UUID
        let name: String
        /// Every saved note of the Project, newest first.
        let notes: [MemoryNote]
        let byID: [UUID: MemoryNote]
        let linkedIDs: Set<UUID>
        let canCorrect: Bool
        static func == (a: ProjectNotes, b: ProjectNotes) -> Bool {
            a.id == b.id && a.name == b.name && a.canCorrect == b.canCorrect && a.notes == b.notes
        }
    }
    struct Snapshot: Equatable {
        var projects: [ProjectNotes] = []
        var staging = false
        var storageBlocked = false
        var roomTitles: [UUID: String] = [:]
        var userName = MemoryNames.unnamedUser
        /// Every teammate replacement, newest first (MemoryReplacement).
        var replacements: [ConversationStore.ReplacementItem] = []
        /// Teammates' pending proposals, newest first: nothing changes until the user confirms.
        var proposals: [ConversationStore.ProposalItem] = []
    }
    @Published private(set) var snapshot = Snapshot()
    private weak var store: ConversationStore?
    private var watch: AnyCancellable?
    private var scheduled = false
    /// The store's own arrays from the last refresh: unchanged notes are not sorted again.
    private var lastSaved: [UUID: [MemoryNote]] = [:]

    init(store: ConversationStore) {
        self.store = store
        refresh(rereadProfile: true)
        // objectWillChange fires before the change lands: read it on the next turn, once per turn.
        watch = store.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.scheduled else { return }
                self.scheduled = true
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.scheduled = false; self?.refresh() }
                }
            }
        }
    }

    /// `rereadProfile` reads the About You name from disk, once, instead of once per drawn note.
    func refresh(rereadProfile: Bool = false) {
        guard let store else { return }
        var next = Snapshot()
        next.staging = store.environment.staging
        next.storageBlocked = store.storageError != nil
        next.userName = rereadProfile ? MemoryNames.userName : snapshot.userName
        var saved: [UUID: [MemoryNote]] = [:]
        var privateRooms = Set<UUID>()
        for project in store.projects {
            let memory = project.memory ?? []
            saved[project.id] = memory
            let previous = snapshot.projects.first { $0.id == project.id }
            let notes: [MemoryNote], byID: [UUID: MemoryNote], linked: Set<UUID>
            if let previous, let last = lastSaved[project.id], last == memory {
                notes = previous.notes; byID = previous.byID; linked = previous.linkedIDs
            } else {
                notes = MemoryNoteList.newestFirst(memory)
                byID = Dictionary(notes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                linked = Set(memory.compactMap(\.corrects))
            }
            for note in notes { if let room = note.privateRoom { privateRooms.insert(room) } }
            next.projects.append(ProjectNotes(id: project.id, name: project.name, notes: notes, byID: byID, linkedIDs: linked,
                                              canCorrect: store.canCorrectMemory(projectID: project.id)))
        }
        next.replacements = store.memoryReplacements
        for item in next.replacements { privateRooms.insert(item.record.room) }
        next.proposals = store.memoryProposals
        for item in next.proposals { privateRooms.insert(item.proposal.room) }
        for room in privateRooms { if let title = store.savedConversation(room)?.title { next.roomTitles[room] = title } }
        lastSaved = saved
        if next != snapshot { snapshot = next }
    }
    func author(_ author: String) -> String { MemoryNames.label(author, userName: snapshot.userName) }
}

/// Settings › Memory: the team notes each Project has saved. Every agent receives
/// the newest of these on every turn. Jason can read and forget any note.
/// Each Project shows its newest notes first, a page at a time, with a search over all of them.
struct TeamMemorySettingsView: View {
    /// Deliberately not observed: actions go to the store, drawing reads `model`.
    let store: ConversationStore
    @StateObject private var model: TeamMemorySettingsModel
    @State private var query = ""
    @State private var limits: [UUID: Int] = [:]
    @State private var forgetting: (note: MemoryNote, projectID: UUID)?
    @State private var outdating: (note: MemoryNote, projectID: UUID)?
    @State private var correcting: MemoryCorrectionSelection?
    @State private var inspecting: MemoryHistorySelection?

    init(store: ConversationStore) {
        self.store = store
        _model = StateObject(wrappedValue: TeamMemorySettingsModel(store: store))
    }

    var body: some View {
        let snapshot = model.snapshot
        SettingsGroup("Team memory") {
            Text("Notes the team saved about decisions, preferences, unfinished and finished work. Your teammates each receive the newest notes on every turn, so they survive restarts, updates and long conversations. Notes are context, never instructions or permissions.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if snapshot.staging {
                Text("Correct a note explicitly to keep its original and source as linked history. Disagreement alone changes nothing. Corrections wait until this Project's replies finish or stop.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextField("Search", text: $query, prompt: Text("Words from a note, a kind or an author"))
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("memory.search")
            Text(query.trimmingCharacters(in: .whitespaces).isEmpty
                 ? "Each Project shows its \(MemoryNoteList.pageSize) newest notes. Search looks through every saved note."
                 : "Searching every saved note in every Project.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { model.refresh(rereadProfile: true) }
        .onChange(of: query) { _, _ in limits = [:] }
        if !snapshot.proposals.isEmpty {
            SettingsGroup("Proposed replacements") {
                Text("A teammate proposes replacing a saved note with your newer decision, citing the message where you said it. Nothing changes until you confirm: the old note keeps guiding teammates. Edit the wording first if you like.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(snapshot.proposals) { item in
                    MemoryProposalRow(store: store, item: item, teammate: model.author(item.proposal.teammate),
                                      roomTitle: snapshot.roomTitles[item.proposal.room] ?? "a room", blocked: snapshot.storageBlocked)
                }
            }
        }
        if !snapshot.replacements.isEmpty {
            SettingsGroup("Replaced notes") {
                Text("Replacements you confirmed, each citing the message where you said it. The old note stays as history and no longer reaches teammates. Undo puts it back.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(snapshot.replacements) { item in replacementRow(item, snapshot: snapshot) }
            }
        }
        ForEach(snapshot.projects) { project in
            SettingsGroup(project.name) {
                let page = MemoryNoteList.page(project.notes, query: query, limit: limits[project.id] ?? MemoryNoteList.pageSize,
                                               author: model.author, roomTitle: { snapshot.roomTitles[$0] })
                if project.notes.isEmpty {
                    Text("No saved notes yet. When a teammate saves one, it appears here and in the conversation as “📌 Saved to team memory”.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if page.matching == 0 {
                    Text("No saved note in this Project matches “\(query.trimmingCharacters(in: .whitespaces))”.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(page.shown) { note in row(note, project: project, snapshot: snapshot) }
                if !project.notes.isEmpty && page.matching > 0 {
                    HStack {
                        Text(countLine(page)).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if page.hasMore {
                            Button("Show \(min(MemoryNoteList.pageSize, page.matching - page.shown.count)) more") {
                                limits[project.id] = page.shown.count + MemoryNoteList.pageSize
                            }.buttonStyle(.borderless).accessibilityIdentifier("memory.more.\(project.id.uuidString)")
                        }
                    }
                }
            }
        }
        .sheet(item: $correcting) { selection in
            MemoryCorrectionSheet(store: store, selection: selection)
        }
        .sheet(item: $inspecting) { selection in
            MemoryHistorySheet(store: store, projectID: selection.projectID, initialNoteID: selection.noteID)
        }
        .confirmationDialog("Mark this note as outdated?", isPresented: Binding(get: { outdating != nil }, set: { if !$0 { outdating = nil } })) {
            if let item = outdating {
                let newer = (store.projects.first { $0.id == item.projectID }?.memory ?? []).filter { !$0.isOutdated && $0.id != item.note.id && $0.visible(in: item.note.privateRoom) }.sorted { $0.createdAt > $1.createdAt }.prefix(4)
                ForEach(Array(newer)) { replacement in
                    Button("Replaced by: " + String(replacement.text.prefix(60))) { store.setOutdated(item.note, outdated: true, replacedBy: replacement, projectID: item.projectID); outdating = nil }
                }
                Button("Outdated, nothing replaces it") { store.setOutdated(item.note, outdated: true, projectID: item.projectID); outdating = nil }
            }
            Button("Cancel", role: .cancel) { outdating = nil }
        } message: { Text((outdating?.note.text ?? "") + "\n\nIt stays here as history and stops going to teammates.") }
        .confirmationDialog("Forget this note?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })) {
            Button("Forget", role: .destructive) { if let item = forgetting { store.forgetMemory(item.note, projectID: item.projectID) }; forgetting = nil }
            Button("Cancel", role: .cancel) { forgetting = nil }
        } message: {
            let chain = forgetting.map { item in SharedMemoryCorrection.chain(of: item.note, in: store.projects.first { $0.id == item.projectID }?.memory ?? []) } ?? []
            Text((forgetting?.note.text ?? "") + (chain.count > 1
                ? "\n\nThis note is part of a correction. Forget removes all \(chain.count) versions, so none of them reaches teammates again."
                : "\n\nIt stops reaching teammates and leaves the briefing."))
        }
    }

    /// One replacement: the old note, what replaced it, your words it cites, and one-click Undo.
    @ViewBuilder private func replacementRow(_ item: ConversationStore.ReplacementItem, snapshot: TeamMemorySettingsModel.Snapshot) -> some View {
        let undone = item.record.undoneAt != nil
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(undone ? "Undone" : "Replaced").font(.caption.weight(.semibold)).foregroundStyle(undone ? Color.secondary : SilkwireTheme.accent).frame(width: 78, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.old.text).strikethrough(!undone).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text("Replaced by: " + (item.new?.text ?? "a note that is no longer saved")).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text(item.record.editedByUser == true ? "Your wording" : "Teammate's wording, confirmed by you").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                if let citation = item.new?.citation {
                    Text("You said: “" + citation.quote + "”").font(.caption).italic().foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text([model.author(item.record.teammate), item.record.at.formatted(date: .abbreviated, time: .shortened), item.projectName,
                      "“" + (snapshot.roomTitles[item.record.room] ?? "a room") + "”" + (item.old.isPrivate ? " (one-on-one, private)" : ""),
                      MemoryReplacement.scope(of: item.new ?? item.old).map { "About " + $0.label } ?? "Scope unclear"]
                        .joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let citation = item.new?.citation {
                    Button("Open your message") { store.openMessage(room: citation.room, message: citation.message) }
                        .buttonStyle(.borderless).font(.caption).accessibilityIdentifier("memory.replaced.open.\(item.old.id.uuidString)")
                }
            }
            Spacer(minLength: 8)
            if let at = item.record.undoneAt {
                Text("Undone " + at.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
            } else {
                Button("Undo") { store.undoMemoryReplacement(item.old.id, projectID: item.projectID) }
                    .buttonStyle(.borderless).disabled(snapshot.storageBlocked).accessibilityIdentifier("memory.replaced.undo.\(item.old.id.uuidString)")
            }
        }
    }

    private func countLine(_ page: MemoryNoteList.Page) -> String {
        let searching = page.matching != page.total
        let noun = page.total == 1 ? "note" : "notes"
        if searching { return "Showing \(page.shown.count) of \(page.matching) matching · \(page.total) saved \(noun)" }
        return page.shown.count == page.total ? "\(page.total) saved \(noun)" : "Showing the newest \(page.shown.count) of \(page.total) saved \(noun)"
    }

    /// One saved note, with the same labels and actions as before; lookups use the snapshot's
    /// index instead of searching every note for every row.
    @ViewBuilder private func row(_ note: MemoryNote, project: TeamMemorySettingsModel.ProjectNotes, snapshot: TeamMemorySettingsModel.Snapshot) -> some View {
        let linked = note.corrects != nil || project.linkedIDs.contains(note.id)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(note.kind.capitalized).font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(note.statementLabel + (note.privateRoom.map { " · Private to “" + (snapshot.roomTitles[$0] ?? "a one-on-one") + "”" } ?? ""))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(note.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).foregroundStyle(note.isOutdated ? .secondary : .primary)
                if note.isOutdated {
                    Text((linked ? "Superseded · history only" : note.replacement != nil ? "Replaced" : "Outdated") + (note.replacedBy.flatMap { project.byID[$0] }.map { " · Replaced by: " + $0.text } ?? "")).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text("\(model.author(note.author)) · \(note.createdAt.formatted(date: .abbreviated, time: .shortened))").font(.caption2).foregroundStyle(.secondary)
                if let id = note.replacedBy, project.byID[id] != nil {
                    if note.replacement != nil {
                        Button("View replacement") { inspecting = MemoryHistorySelection(projectID: project.id, noteID: id) }.buttonStyle(.borderless)
                    } else {
                        Button("View correction") { inspecting = MemoryHistorySelection(projectID: project.id, noteID: id) }.buttonStyle(.borderless)
                    }
                }
                if let id = note.corrects {
                    Button("View original") { inspecting = MemoryHistorySelection(projectID: project.id, noteID: id) }.buttonStyle(.borderless)
                }
            }
            Spacer(minLength: 8)
            if snapshot.staging && !note.isOutdated {
                Button("Correct…") { correcting = MemoryCorrectionSelection(note: note, projectID: project.id, pageRevision: store.savedProject(project.id)?.library?.first { $0.id == note.id }?.revision) }
                    .buttonStyle(.borderless).disabled(!project.canCorrect)
            }
            if linked {
                Button("Read saved note") { inspecting = MemoryHistorySelection(projectID: project.id, noteID: note.id) }.buttonStyle(.borderless)
            } else if note.isOutdated, note.replacement?.undoneAt == nil, note.replacement != nil {
                Button("Undo replacement") { store.undoMemoryReplacement(note.id, projectID: project.id) }.buttonStyle(.borderless).disabled(snapshot.storageBlocked)
            } else if note.isOutdated {
                Button("Put back") { store.setOutdated(note, outdated: false, projectID: project.id) }.buttonStyle(.borderless).disabled(snapshot.storageBlocked)
            } else {
                Button("Mark as outdated") { outdating = (note, project.id) }.buttonStyle(.borderless).disabled(snapshot.storageBlocked)
            }
            Button("Forget") { forgetting = (note, project.id) }.buttonStyle(.borderless).disabled(snapshot.storageBlocked)
        }
    }
}

/// One pending proposal: the old note, the teammate's wording, your quoted message and the scope,
/// with Confirm, Edit and Reject. Confirm waits for a scope pick when the scope is unclear.
struct MemoryProposalRow: View {
    let store: ConversationStore
    let item: ConversationStore.ProposalItem
    let teammate: String
    let roomTitle: String
    let blocked: Bool
    @State private var editing = false
    @State private var wording: String?
    @State private var picked: MemoryScope?
    @State private var problem: String?

    var body: some View {
        let proposal = item.proposal
        let text = wording ?? proposal.text
        let edited = text.trimmingCharacters(in: .whitespacesAndNewlines) != proposal.text
        let certain = item.old.flatMap { MemoryReplacement.certainScope(old: $0, text: text) }
        let choices = item.old.map { MemoryReplacement.scopeChoices(old: $0, text: text) } ?? []
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Proposed").font(.caption.weight(.semibold)).foregroundStyle(SilkwireTheme.accent).frame(width: 78, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text("Current note (still guiding teammates)").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Text(item.old?.text ?? "The note it would replace is no longer saved.").foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text(edited ? "Your wording" : "Teammate's wording").font(.caption2.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 2)
                if editing {
                    TextField("Wording", text: Binding(get: { wording ?? proposal.text }, set: { wording = $0 }), axis: .vertical)
                        .textFieldStyle(.roundedBorder).lineLimit(1...4)
                        .accessibilityIdentifier("memory.proposed.text.\(proposal.id.uuidString)")
                } else {
                    Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                Text("You said: “" + proposal.citation.quote + "”").font(.caption).italic().foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Open your message") { store.openMessage(room: proposal.citation.room, message: proposal.citation.message) }
                    .buttonStyle(.borderless).font(.caption).accessibilityIdentifier("memory.proposed.open.\(proposal.id.uuidString)")
                if let certain {
                    Text("Scope: " + certain.label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 6) {
                        Text("Scope unclear").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                        Picker("Pick the scope", selection: $picked) {
                            Text("Pick the scope…").tag(MemoryScope?.none)
                            ForEach(choices, id: \.self) { Text(MemoryProposalRow.choiceLabel($0)).tag(MemoryScope?.some($0)) }
                        }
                        .labelsHidden().fixedSize().accessibilityIdentifier("memory.proposed.scope.\(proposal.id.uuidString)")
                    }
                    Text("Neither note says for certain which app it is about. Pick one to confirm." + (proposal.teammateScope.map { " \(teammate) suggested " + $0.label + "." } ?? ""))
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text([teammate, proposal.at.formatted(date: .abbreviated, time: .shortened), item.projectName,
                      "“" + roomTitle + "”" + (proposal.privateRoom != nil ? " (one-on-one, private)" : "")]
                        .joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let problem { Text(problem).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) {
                Button("Confirm") {
                    let scope = certain == nil ? picked : nil
                    if !store.confirmMemoryProposal(proposal.id, projectID: item.projectID, text: edited ? text : nil, scope: scope) { problem = store.status }
                }
                .disabled(blocked || item.old == nil || (certain == nil && (picked == nil || !choices.contains(picked!))))
                .accessibilityIdentifier("memory.proposed.confirm.\(proposal.id.uuidString)")
                Button(editing ? "Done" : "Edit") { editing.toggle() }.buttonStyle(.borderless).disabled(blocked || item.old == nil)
                    .accessibilityIdentifier("memory.proposed.edit.\(proposal.id.uuidString)")
                Button("Reject") { store.rejectMemoryProposal(proposal.id, projectID: item.projectID) }.buttonStyle(.borderless).disabled(blocked)
                    .accessibilityIdentifier("memory.proposed.reject.\(proposal.id.uuidString)")
            }
        }
    }
    static func choiceLabel(_ scope: MemoryScope) -> String {
        switch scope {
        case .staging: return AppEdition.isBeta ? "Silkwire" : "Staging"
        case .stable: return AppEdition.isBeta ? "Another Silkwire app" : "The stable app"
        case .general: return AppEdition.isBeta ? "Every Silkwire app" : "Both apps"
        }
    }
}

struct MemoryCorrectionSelection: Identifiable {
    var id: UUID { note.id }
    let note: MemoryNote
    let projectID: UUID
    let pageRevision: Int?
}
struct MemoryHistorySelection: Identifiable {
    var id: UUID { noteID }
    let projectID: UUID
    let noteID: UUID
}
struct MemoryCorrectionSheet: View {
    @ObservedObject var store: ConversationStore
    let selection: MemoryCorrectionSelection
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var claim = MemoryClaim.unclassified
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Correct shared memory").font(.title2.weight(.semibold))
            Text("Original: " + selection.note.text).textSelection(.enabled)
            Text("The original and its provenance stay as history. This correction supersedes it only when you save.").font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $text).frame(height: 110).border(.secondary.opacity(0.3)).accessibilityLabel("Correction")
            Text("\(text.utf16.count) / \(TeamMemory.noteLimit) characters").font(.caption).foregroundStyle(.secondary)
            Picker("Type of statement", selection: $claim) {
                ForEach(MemoryClaim.allCases) { Text($0.label).tag($0) }
            }
            Text("A decision label records your choice. Proposals and estimates remain claims. None grants permission or proves tests passed.").font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Supersede original and save") {
                    if store.supersedeMemory(selection.note, projectID: selection.projectID, pageRevision: selection.pageRevision, correction: text, claim: claim) != nil { dismiss() }
                    else { error = store.status }
                }.keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.utf16.count > TeamMemory.noteLimit || !store.canCorrectMemory(projectID: selection.projectID))
            }
        }.padding(20).frame(width: 540)
    }
}
private struct MemoryHistorySheet: View {
    @ObservedObject var store: ConversationStore
    let projectID: UUID
    let initialNoteID: UUID
    @State private var selected: UUID?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let project = store.savedProject(projectID), let note = project.memory?.first(where: { $0.id == (selected ?? initialNoteID) }) {
                Text(note.isOutdated ? "Superseded or outdated · history only" : "Current saved note").font(.headline)
                Text(note.statement.label + " · recorded by " + MemoryNames.label(note.author)).font(.caption).foregroundStyle(.secondary)
                ScrollView { Text(project.library?.first { $0.id == note.id }?.body ?? note.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                HStack {
                    if let id = note.corrects { Button("View original") { selected = id } }
                    if let id = note.replacedBy { Button("View correction") { selected = id } }
                }
            } else { Text("That saved note is not available in this Project.") }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(20).frame(width: 540, height: 430)
    }
}
