import SwiftUI

/// Who has a step left in OpenRouter setup (Jason, Dec 4): the person's next step first; after a
/// successful Check, that the key worked and that chat is on (pay per use), so
/// nobody keeps checking again. Check stays a separate click; this never sends anything.
enum OpenRouterSetupStatus {
    enum Who: Equatable { case you, done, silkwire }
    struct Line: Equatable { let who: Who; let text: String; var note: String? = nil }
    static let chatOn = "Chat is on"
    static let chatOnNote = "Pay per use. Each reply shows the tokens and cost OpenRouter reports. You're set, so there's no need to check again."
    static func lines(hasKey: Bool, modelChosen: Bool, checked: Bool) -> [Line] {
        if checked { return [Line(who: .done, text: "Key checked"), Line(who: .done, text: chatOn, note: chatOnNote)] }
        if !hasKey { return [Line(who: .you, text: "Enter your key")] }
        if !modelChosen { return [Line(who: .you, text: "Choose a model", note: "Browse text models, then pick one.")] }
        return [Line(who: .you, text: "Check your key", note: "Optional. Check is the separate button below.")]
    }
}

/// The OpenRouter setup sheet's state and its three explicit calls (Browse, Check, Show key
/// usage). Cancel saves nothing, contacts no provider and creates no room: it drops the typed key,
/// stops any call in flight and refuses every later call and save.
@MainActor final class OpenRouterSetupModel: ObservableObject {
    let existing: OpenRouterSeat?
    private let store: ConversationStore
    private let newID = UUID()
    @Published var key = "" {
        didSet { guard key != oldValue else { return }; models = []; selected = existing?.model ?? ""; checkResult = ""; creditSummary = ""; checked = false }
    }
    @Published var models: [OpenRouterModel] = []
    @Published var search = ""
    @Published var selected = "" {
        didSet { guard selected != oldValue else { return }; checkResult = ""; checked = false }
    }
    @Published var name = ""
    @Published var job = ""
    @Published private(set) var problem = ""
    /// Why the name can't be saved, shown under the name field (teammate-names-1).
    @Published private(set) var nameProblem = ""
    @Published private(set) var checkResult = ""
    @Published private(set) var creditSummary = ""
    @Published private(set) var loading = false
    /// True only after a Check that OpenRouter completed, for this key and model.
    @Published private(set) var checked = false
    private(set) var cancelled = false
    private var work: Task<Void, Never>?

    init(store: ConversationStore, existing: OpenRouterSeat? = nil) {
        self.store = store; self.existing = existing
        if let existing { name = existing.name; job = existing.job; selected = existing.model }
    }

    var canSave: Bool {
        guard !cancelled, !loading, !name.isEmpty, !job.isEmpty, !selected.isEmpty else { return false }
        if existing != nil && key.isEmpty { return true }
        return !key.isEmpty && models.contains { $0.id == selected }
    }
    var hasKey: Bool { !key.isEmpty || existing != nil }
    var status: [OpenRouterSetupStatus.Line] { OpenRouterSetupStatus.lines(hasKey: hasKey, modelChosen: !selected.isEmpty, checked: checked) }
    var matches: [OpenRouterModel] {
        models.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.id.localizedCaseInsensitiveContains(search) }
    }

    private func credential() throws -> String {
        if key.isEmpty, let existing { return try store.openRouter.readSecret(existing.id) }
        return key
    }
    /// Runs one call at a time; a cancelled sheet starts none and keeps no result.
    @discardableResult private func run(_ body: @escaping @MainActor (OpenRouterSetupModel) async -> Void) -> Task<Void, Never>? {
        guard !loading, !cancelled else { return nil }
        loading = true
        let task = Task { [weak self] in
            guard let self else { return }
            await body(self)
            self.loading = false; self.work = nil
        }
        work = task
        return task
    }
    @discardableResult func browse() -> Task<Void, Never>? {
        run { model in
            model.problem = ""
            do {
                let list = try await model.store.openRouter.models(key: model.credential())
                guard !model.cancelled else { return }
                model.models = list
                if !list.contains(where: { $0.id == model.selected }) { model.selected = list.first?.id ?? "" }
                if list.isEmpty { model.problem = "No text models are available for this account." }
            } catch { if !model.cancelled { model.problem = OpenRouterClient.problem(error) } }
        }
    }
    @discardableResult func check() -> Task<Void, Never>? {
        run { model in
            model.problem = ""; model.checkResult = ""; model.checked = false
            do {
                let result = try await model.store.openRouter.checkSetup(model: model.selected, key: model.credential())
                guard !model.cancelled else { return }
                model.checkResult = result.label; model.checked = true
            } catch { if !model.cancelled { model.problem = OpenRouterClient.problem(error) } }
        }
    }
    @discardableResult func showKeyUsage() -> Task<Void, Never>? {
        run { model in
            model.problem = ""; model.creditSummary = ""
            do {
                let usage = try await model.store.openRouter.keyUsage(key: model.credential())
                guard !model.cancelled else { return }
                model.creditSummary = usage.label
            } catch { if !model.cancelled { model.problem = OpenRouterClient.problem(error) } }
        }
    }
    /// Saves the teammate (and a new key) and, for a new one, creates its room. False if refused.
    func save(createRoom: Bool = true) -> Bool {
        guard !cancelled else { return false }
        nameProblem = ""
        // The one name check every teammate uses (teammate-names-1); its reason shows under the
        // name field. A teammate keeping the name it already has isn't checked again.
        let title: String
        if let existing, existing.name == name { title = name }
        else {
            switch ConversationStore.checkSeatName(name, for: OpenRouterSeat(id: existing?.id ?? newID, name: "", job: "", model: "").agent) {
            case .ok(let clean): title = clean
            case let refused: nameProblem = refused.problem ?? ""; return false
            }
        }
        let role = job.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !role.isEmpty, role.count <= 500,
              !role.contains(where: \.isNewline) else { problem = "Use a one-line job up to 500 characters."; return false }
        var seat = OpenRouterSeat(id: existing?.id ?? newID, name: title, job: role, model: selected)
        // What the model takes as input, from the models list Browse read (never from its name).
        // Without a fresh list, an unchanged model keeps what was read before.
        if let listed = models.first(where: { $0.id == selected }) {
            seat.inputs = OpenRouterSeat.ModelInputs(model: selected, modalities: listed.architecture?.input_modalities ?? [], checkedAt: Date())
        } else if existing?.inputs?.model == selected { seat.inputs = existing?.inputs }
        do {
            try store.saveOpenRouterSetup(seat, replacementKey: key, createRoom: createRoom && existing == nil)
            key = ""; return true
        } catch {
            // A name the store refused (a teammate added meanwhile) reads under the name field too.
            if ConversationStore.checkSeatName(seat.name, for: seat.agent).problem == error.localizedDescription { nameProblem = error.localizedDescription }
            else { problem = OpenRouterClient.problem(error) }
            return false
        }
    }
    /// Cancel: nothing saved, no provider contacted, no room created.
    func cancel() {
        cancelled = true
        work?.cancel(); work = nil
        key = ""
    }
}

struct OpenRouterSetupView: View {
    @ObservedObject var store: ConversationStore
    var existing: OpenRouterSeat?
    let createRoom: Bool
    var done: () -> Void
    var created: () -> Void = {}
    @StateObject private var model: OpenRouterSetupModel

    init(store: ConversationStore, existing: OpenRouterSeat? = nil, model: OpenRouterSetupModel? = nil, createRoom: Bool = true, done: @escaping () -> Void, created: @escaping () -> Void = {}) {
        self.createRoom = createRoom; self.store = store; self.existing = existing; self.done = done; self.created = created
        _model = StateObject(wrappedValue: model ?? OpenRouterSetupModel(store: store, existing: existing))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? "Add an OpenRouter teammate" : "OpenRouter teammate").font(.title2.bold())
            Text("Chat · pay per use").foregroundStyle(.secondary)
            OpenRouterSetupStatusView(lines: model.status)
            SecureField(existing == nil ? "OpenRouter API key" : "Replacement API key (optional)", text: $model.key)
            Button("Browse text models") { model.browse() }
                .disabled(model.loading || (model.key.isEmpty && existing == nil))
            if !model.models.isEmpty {
                TextField("Search models", text: $model.search)
                List(model.matches, selection: $model.selected) { item in
                    VStack(alignment: .leading) {
                        Text(item.name)
                        Text(item.id + " · " + (item.acceptsImages ? OpenRouterCitizen.textAndPictures : OpenRouterCitizen.textOnly)).font(.caption).foregroundStyle(.secondary)
                    }.tag(item.id)
                }.frame(minHeight: 110, idealHeight: 165, maxHeight: 210)
            }
            if !model.selected.isEmpty {
                Text("Model · " + model.selected + (model.models.first { $0.id == model.selected }.map { " · " + ($0.acceptsImages ? OpenRouterCitizen.textAndPictures : OpenRouterCitizen.textOnly) } ?? "")).font(.callout)
            }
            HStack {
                Button("Check") { model.check() }
                    .disabled(model.selected.isEmpty || (model.key.isEmpty && existing == nil))
                Button("Show key usage") { model.showKeyUsage() }
                    .disabled(model.key.isEmpty && existing == nil)
            }
            Text("Check sends a fixed test sentence and may cost a fraction of a cent.").font(.caption)
            if !model.checkResult.isEmpty { Text(model.checkResult).font(.callout) }
            if !model.creditSummary.isEmpty { Text(model.creditSummary).font(.callout) }
            TextField("Teammate name", text: $model.name)
            if !model.nameProblem.isEmpty { Text(model.nameProblem).font(.callout).foregroundStyle(.red) }
            TextField("One-line job", text: $model.job)
            if !model.problem.isEmpty { Text(model.problem).foregroundStyle(.secondary) }
            HStack {
                Button("Cancel") { model.cancel(); done() }
                Spacer()
                Button(existing == nil ? (createRoom ? "Start one-on-one" : "Add teammate") : "Save changes") {
                    if model.save(createRoom: createRoom) { done(); if existing == nil { created() } }
                }
                    .buttonStyle(.borderedProminent).filledControl()
                    .disabled(!model.canSave)
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width: 480)
        .disabled(model.loading)
    }
}

/// The status lines: your step, done, or Silkwire's step.
struct OpenRouterSetupStatusView: View {
    let lines: [OpenRouterSetupStatus.Line]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(lines, id: \.text) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: symbol(line.who)).foregroundStyle(color(line.who))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(prefix(line.who) + line.text).font(.callout.weight(.semibold))
                        if let note = line.note { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .accessibilityIdentifier("openRouter.status")
    }
    private func prefix(_ who: OpenRouterSetupStatus.Who) -> String {
        switch who { case .you: return "Your step: "; case .silkwire: return "Silkwire's step: "; case .done: return "" }
    }
    private func symbol(_ who: OpenRouterSetupStatus.Who) -> String {
        switch who { case .you: return "arrow.right.circle"; case .silkwire: return "hourglass.circle"; case .done: return "checkmark.circle.fill" }
    }
    private func color(_ who: OpenRouterSetupStatus.Who) -> Color {
        switch who { case .you: return SettingsInk.link; case .silkwire: return SettingsInk.ink3; case .done: return SettingsInk.ok }
    }
}

/// The one-on-one header's note (openrouter-citizens): the exact model id and what they receive.
struct OpenRouterHeaderBadge: View {
    let seat: OpenRouterSeat
    var model: String { seat.model }
    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: model).font(.system(size: 11.5).monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Text(OpenRouterCitizen.oneOnOneReceives(seat)).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 6).padding(.vertical, 2).overlay(Capsule().strokeBorder(SilkwireTheme.line, lineWidth: 1))
        }
        .accessibilityElement(children: .combine).accessibilityLabel("Model \(model), " + OpenRouterCitizen.oneOnOneReceives(seat))
        .accessibilityIdentifier("openRouter.header")
    }
}

/// Settings › Permissions (openrouter-citizens): OpenRouter teammates with everything Off.
/// Text only is what they are in this build, so nothing here can be switched.
struct OpenRouterPermissionsSection: View {
    let seats: [OpenRouterSeat]
    /// Live switches (tools-for-every-seat-1). Nil shows those rows Off.
    var web: WebAccessCenter?
    var tools: SeatToolsCenter?
    /// Never offered to an OpenRouter teammate, in any build.
    static let neverRows = ["Computer control", "Keychain", "Stable library", "Memory and Alexandria", "Background work"]
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionTitle(title: "OpenRouter teammates", scope: "Every room")
            SettingsCard {
                ForEach(Array(seats.enumerated()), id: \.element.id) { index, seat in
                    SettingsCardRow(divider: index < seats.count - 1) {
                        OpenRouterPermissionsRow(seat: seat, web: web ?? WebAccessCenter(directory: nil, sites: [], levels: [:]), tools: tools ?? SeatToolsCenter(grants: [:]))
                    }
                }
            }
        }
    }
}

private struct OpenRouterPermissionsRow: View {
    let seat: OpenRouterSeat
    @ObservedObject var web: WebAccessCenter
    @ObservedObject var tools: SeatToolsCenter
    var body: some View {
        let rows: [(String, String)] = [
            ("Web access", web.level(for: seat.agent).title),
            ("Project files", tools.isOn(.projectRead, agent: seat.agent) ? "On" : "Off"),
            ("Builds", tools.isOn(.builds, agent: seat.agent) ? "On" : "Off"),
        ] + OpenRouterPermissionsSection.neverRows.map { ($0, "Off") }
        HStack(alignment: .top, spacing: 12) {
            TeammateLogoAvatar(agent: seat.agent, name: seat.name, size: TeammateLogoAvatar.settingsRow)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(seat.name).font(.system(size: 15, weight: .medium))
                    Text(OpenRouterCitizen.receives(seat)).font(.system(size: 12, weight: .medium)).foregroundStyle(SettingsInk.ink2)
                        .padding(.horizontal, 7).padding(.vertical, 2).overlay(Capsule().strokeBorder(SettingsInk.line2, lineWidth: 1))
                    Text(verbatim: seat.model).font(.system(size: 12.5).monospaced()).foregroundStyle(SettingsInk.ink3).lineLimit(1).truncationMode(.middle)
                }
                FlowRow(spacing: 6) {
                    ForEach(rows, id: \.0) { row in
                        Text(row.0 + ": " + row.1).font(.system(size: 13)).foregroundStyle(SettingsInk.ink2)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(SettingsInk.cardRaised, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                Text("Web access, Project files and builds are set above. Computer control, Keychain and the stable library stay off for OpenRouter teammates.")
                    .font(.system(size: 12.5)).foregroundStyle(SettingsInk.ink3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("permissions.openRouter.\(seat.agent)")
    }
}

/// Adding an OpenRouter teammate to a shared room (openrouter-citizens): what they will see,
/// the exact messages and cutoff, and where the text goes. Nothing is shared until Add is pressed.
struct OpenRouterAddSheet: View {
    let seat: OpenRouterSeat
    let roomTitle: String
    let messages: [Message]
    /// The choice and, for Recent history, the exact messages the sheet counted (by ID).
    let confirm: (OpenRouterRoomMember.Sharing, [UUID]) -> Void
    let cancel: () -> Void
    /// Jason's decision (Dec 6): Recent history is the default.
    static let defaultSharing: OpenRouterRoomMember.Sharing = .recentHistory
    @State var sharing: OpenRouterRoomMember.Sharing = OpenRouterAddSheet.defaultSharing
    /// The messages Recent history counted when the sheet opened: exactly these are offered,
    /// and Add saves exactly these IDs, whatever arrives while the sheet is open.
    @State private var recent: OpenRouterRoomShare.Recent
    init(seat: OpenRouterSeat, roomTitle: String, messages: [Message], confirm: @escaping (OpenRouterRoomMember.Sharing, [UUID]) -> Void, cancel: @escaping () -> Void) {
        self.seat = seat; self.roomTitle = roomTitle; self.messages = messages; self.confirm = confirm; self.cancel = cancel
        _recent = State(initialValue: OpenRouterRoomShare.recent(messages))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                TeammateLogoAvatar(agent: seat.agent, name: seat.name, size: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add \(seat.name) to \(roomTitle)").font(.system(size: 17, weight: .semibold))
                    Text(verbatim: seat.model + " · " + OpenRouterCitizen.receives(seat)).font(.system(size: 13)).foregroundStyle(SettingsInk.ink2)
                }
            }
            Text("What will \(seat.name) see?").font(.system(size: 14.5, weight: .medium))
            VStack(alignment: .leading, spacing: 10) {
                choice(.recentHistory, detail: recent.count == 0
                       ? "There are no messages to share yet, so nothing earlier is included."
                       : "\(recent.count) recent message\(recent.count == 1 ? "" : "s"), from \(OpenRouterCitizen.cutoffLabel(recent.oldest ?? Date())) on. Nothing older, now or later.")
                choice(.fromNow, detail: "Only messages written after you add \(seat.name). Nothing from before.")
            }
            Text(OpenRouterCitizen.disclosure(name: seat.name)).font(.system(size: 13)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("openRouter.add.disclosure")
            Text("\(seat.name) gets a turn only on messages you invite them to, or when a teammate hands them the floor. Their replies are text only: files, memory, web, computer control and markers stay off.")
                .font(.system(size: 13)).foregroundStyle(SettingsInk.ink3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Add \(seat.name)") { confirm(sharing, sharing == .recentHistory ? recent.ids : []) }
                    .buttonStyle(.borderedProminent).filledControl().keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("openRouter.add.confirm")
            }
        }
        .padding(20).frame(width: 440)
        .background(SettingsInk.card)
        .accessibilityIdentifier("openRouter.add")
    }
    private func choice(_ value: OpenRouterRoomMember.Sharing, detail: String) -> some View {
        Button { sharing = value } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: sharing == value ? "largecircle.fill.circle" : "circle").foregroundStyle(sharing == value ? SilkwireTheme.accent : SettingsInk.ink3)
                VStack(alignment: .leading, spacing: 3) {
                    Text(OpenRouterCitizen.sharingTitle(value) + (value == .recentHistory ? " (default)" : "")).font(.system(size: 14.5, weight: .medium))
                    Text(detail).font(.system(size: 13)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10).contentShape(Rectangle())
            .background(sharing == value ? SettingsInk.selected : Color.clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(sharing == value ? SettingsInk.selectedEdge : SettingsInk.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OpenRouterCitizen.sharingTitle(value) + (value == Self.defaultSharing ? " (default)" : "") + (sharing == value ? ", chosen" : "") + ". " + detail)
        .accessibilityAddTraits(sharing == value ? .isSelected : [])
        .accessibilityIdentifier("openRouter.add." + value.rawValue)
    }
}
