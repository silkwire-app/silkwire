import SwiftUI

/// The room's Team panel (redesign 4): who is in this room and how each one is doing here.
/// Everything in it touches this room only and says so; the account and defaults live in
/// Settings › Teammates. Opens from the composer's Team button.
struct TeamSettingsPanel: View {
    @ObservedObject var store: ConversationStore
    @Binding var selected: String
    /// The room these settings belong to (a pane's); nil is the open room.
    var room: UUID? = nil
    /// Escape closes the panel and hands the keyboard back to the typing area.
    var close: () -> Void = {}
    @State private var keyMonitor: Any?
    /// The panel answers only for its own window and the window it opened from.
    @State private var hostWindow: NSWindow?
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    /// A view inside the panel, so key handling can tell the panel's own search field from the
    /// composer behind it (they can share a window).
    @State private var anchor = PanelAnchor()
    @State private var problem = ""
    /// The OpenRouter teammate whose add sheet is open (openrouter-citizens).
    @State private var addingRouter: String?
    /// The OpenRouter teammate whose models-list check is running, and its last answer.
    @State private var checkingPictures: String?
    @State private var picturesProblem = ""
    /// The keyboard ring: "t:<agent>" on a teammate, or "a:" on the status card's main action.
    @State private var cursor: String?
    /// The width of the window the panel opened from, kept current as that window resizes.
    @State private var ownerWidth: CGFloat?
    private var panelWidth: CGFloat { TeamSettingsCatalog.panelWidth(available: ownerWidth ?? NSApp.mainWindow?.frame.width) }
    /// A popover's own window is only as wide as the panel, so measure the window behind it.
    private func owner(of window: NSWindow) -> NSWindow? {
        window.parent ?? (String(describing: type(of: window)).contains("Popover") ? NSApp.mainWindow : window)
    }

    private var roomID: UUID { room ?? store.conversation.id }
    private var roomRecord: Conversation { room.flatMap(store.savedConversation) ?? store.conversation }
    private var roomTitle: String { roomRecord.title }
    private var members: [String] { roster.members }
    /// Project teammates who aren't in this room (never in it, or turned off here).
    private var outside: [String] { roster.outside }
    /// Who is in this room and who isn't, worked out once per drawing pass (typing-smooth): the
    /// body reads `agent`, `members` and `outside` many times, and each read worked out the
    /// room's participants again (`outside` once more for every teammate it filtered), so with
    /// the panel open every draft commit or reply word recomputed the roster dozens of times.
    /// Kept for one run-loop turn and one store change (ConversationStore.drawEpoch).
    @State private var rosterBox = RosterBox()
    private final class RosterBox { var key: (turn: Int, epoch: UInt64, room: UUID)?; var value: (members: [String], outside: [String]) = ([], []) }
    private var roster: (members: [String], outside: [String]) {
        let key = (turn: DrawTurn.number, epoch: store.drawEpoch, room: roomID)
        if let kept = rosterBox.key, kept == key { return rosterBox.value }
        let inside = store.teamSettingsAgents(in: room)
        var others: [String] = []
        if roomRecord.focusedAgent == nil, let project = roomRecord.projectID.flatMap(store.savedProject) {
            let remote = store.environment.remoteConnectionsEnabled ? RemoteOpenClawCatalog.records.map(\.agent) : []
            others = (ConversationStore.liveTeam(project) + remote).filter { !inside.contains($0) && agents.contains($0) }
            // OpenRouter teammates can join any shared room, but only when Jason adds them.
            others += store.addableOpenRouterTeammates(in: roomID).filter { !inside.contains($0) }
        }
        rosterBox.key = key; rosterBox.value = (inside, others)
        return (inside, others)
    }
    private var agent: String { (members + outside).contains(selected) ? selected : members.first ?? selected }
    private var inRoom: Bool { members.contains(agent) }
    private var name: String { names[agent] ?? agent }
    private var detail: ConnectionDetail? { store.connectionDetails(in: room).first { $0.agent == agent } }
    private var account: TeammateAccountMarker { store.accountMarker(agent) }
    private var locked: Bool { roomRecord.archived || store.storageError != nil }

    var body: some View {
        SilkwireClock { now in
            HStack(alignment: .top, spacing: 0) {
                list(now: now).frame(width: min(236, panelWidth * 0.36))
                Rectangle().fill(SettingsInk.line).frame(width: 1)
                ScrollView { detailColumn(now: now).padding(20) }.frame(maxWidth: .infinity)
            }
        }
        .frame(width: panelWidth, height: 540)
        .background(SettingsInk.card)
        .background(PanelViewReader(anchor: anchor))
        .background(PanelWindowReader { window in
            hostWindow = window
            if let width = window.flatMap(owner(of:))?.frame.width, width != ownerWidth { ownerWidth = width }
        })
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
            guard let resized = note.object as? NSWindow, let hostWindow, resized === owner(of: hostWindow) else { return }
            ownerWidth = resized.frame.width
        }
        .onAppear { cursor = "t:" + agent; installKeys() }
        .onDisappear { if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }; keyMonitor = nil }
        .accessibilityElement(children: .contain).accessibilityLabel("Team in \(roomTitle)")
    }

    // MARK: Left column

    private func list(now: Date) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text("Team in \(roomTitle)").font(.system(size: 15, weight: .semibold)).lineLimit(1).padding(.horizontal, 8).padding(.bottom, 6)
                    .accessibilityAddTraits(.isHeader)
                if members.count + outside.count > 6 {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(SettingsInk.ink3)
                        TextField("Find in this room", text: $query).textFieldStyle(.plain).focused($searchFocused)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .background(SettingsInk.field, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(SettingsInk.line2, lineWidth: 1))
                    .padding(.bottom, 4)
                }
                ForEach(members.filter(matches), id: \.self) { item in row(item, now: now) }
                let others = outside.filter(matches)
                if !others.isEmpty {
                    Text("Not in this room · \(others.count)").font(.system(size: 12.5, weight: .medium)).foregroundStyle(SettingsInk.ink3)
                        .padding(.horizontal, 8).padding(.top, 12)
                    ForEach(others, id: \.self) { item in row(item, now: now) }
                }
            }.padding(12)
        }
    }

    private func matches(_ item: String) -> Bool { query.isEmpty || (names[item] ?? item).localizedCaseInsensitiveContains(query) }

    private func row(_ item: String, now: Date) -> some View {
        let marker = members.contains(item) ? store.roomMarker(item, in: roomID, now: now) : nil
        let label = marker.map(\.shortLabel) ?? "Not in this room"
        let override = members.contains(item) && !store.roomOverride(item, in: room).isDefault
        return Button { selected = item; problem = ""; cursor = "t:" + item } label: {
            HStack(spacing: 10) {
                TeammateLogoAvatar(agent: item, name: names[item] ?? item, size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(names[item] ?? item).font(.system(size: 15, weight: .medium)).lineLimit(1)
                        if override { Text("Override").font(.system(size: 11, weight: .medium)).padding(.horizontal, 5).padding(.vertical, 1).overlay(Capsule().strokeBorder(SettingsInk.selectedEdge, lineWidth: 1)) }
                    }
                    RoomMarkerView(marker: marker ?? .off, text: label, font: .system(size: 13.5)).foregroundStyle(SettingsInk.ink2).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 8).contentShape(Rectangle())
            .background(item == agent ? SettingsInk.selected : .clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(cursor == "t:" + item ? SilkwireTheme.accent : item == agent ? SettingsInk.selectedEdge : .clear, lineWidth: cursor == "t:" + item ? 2 : 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(names[item] ?? item), \(label)\(override ? ", overrides the default here" : "")")
        .accessibilityAddTraits(item == agent ? .isSelected : [])
    }

    // MARK: Right column

    private func detailColumn(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                TeammateLogoAvatar(agent: agent, name: name, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 18, weight: .semibold))
                    Text("in \(roomTitle)").font(.system(size: 14)).foregroundStyle(SettingsInk.ink2)
                }
                Spacer()
                PanelCloseButton(label: "Close Team panel", action: close)
            }
            if let router = OpenRouterSeats.seat(agent) { openRouterCard(router) } else {
            statusCard(now: now)
            if inRoom { modelCard }
            }
            if inRoom {
                Button("Remove \(name) from this room") { change(included: false) }
                    .buttonStyle(.plain).font(.system(size: 14.5)).foregroundStyle(SettingsInk.danger)
                    .disabled(locked || !canChangeMembers)
                    .help(canChangeMembers ? "Only \(roomTitle) changes. The account and other rooms are untouched." : "Room members can change in an idle team room, for built-in teammates.")
            }
            if !problem.isEmpty { Text(problem).font(.system(size: 13)).foregroundStyle(SettingsInk.warn).fixedSize(horizontal: false, vertical: true) }
            footer
        }
    }

    private var canChangeMembers: Bool {
        // Remote teammates join and leave through their own membership call (any team room).
        RemoteTeammatePolicy.isRemote(agent) || OpenRouterSeat.owns(agent) ? roomRecord.focusedAgent == nil : roomRecord.focusedAgent == nil && roomRecord.roomMembers != nil
    }

    /// An OpenRouter teammate here: what they see and can do, or the add sheet.
    @ViewBuilder private func openRouterCard(_ seat: OpenRouterSeat) -> some View {
        if addingRouter == seat.agent {
            OpenRouterAddSheet(seat: seat, roomTitle: roomTitle, messages: roomRecord.messages,
                               confirm: { sharing, approved in addRouter(seat.agent, sharing: sharing, approved: approved) },
                               cancel: { addingRouter = nil })
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(SettingsInk.line, lineWidth: 1))
        } else {
            panelCard("Status") {
                if let member = roomRecord.openRouterMembers?.first(where: { $0.agent == seat.agent }) {
                    RoomMarkerView(marker: .off, text: "In this room · " + store.guestBadge(seat.agent), font: .system(size: 16, weight: .semibold))
                    Text(OpenRouterCitizen.sees(member)).font(.system(size: 14)).foregroundStyle(SettingsInk.ink2)
                    Text("Gets a turn only on messages you invite \(seat.name) to, or when a teammate hands them the floor.").font(.system(size: 14)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                } else {
                    RoomMarkerView(marker: .off, text: "Not in this room", font: .system(size: 16, weight: .semibold))
                    Text(OpenRouterCitizen.disclosure(name: seat.name)).font(.system(size: 14)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                    Button("Add \(seat.name) to this room…") { problem = ""; addingRouter = seat.agent }.settingsButton(.primary)
                        .disabled(locked || !canChangeMembers)
                }
            }
            panelCard("Model") {
                Text(verbatim: seat.model).font(.system(size: 14).monospaced())
                Text(OpenRouterCitizen.receives(seat)).font(.system(size: 14, weight: .semibold))
                    .accessibilityIdentifier("openRouter.receives")
                Text(OpenRouterCitizen.receivesDetail(seat) + " Change the model in Settings › Teammates.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("openRouter.receivesDetail")
                HStack(spacing: 8) {
                    // A read of OpenRouter's models list only; nothing from any room is sent.
                    Button(seat.pictures == .unchecked ? "Check" : "Check again") { checkPictures(seat.agent) }
                        .settingsButton().disabled(checkingPictures != nil)
                        .help("Reads OpenRouter's models list for this model's input types. Nothing from any room is sent.")
                    if checkingPictures == seat.agent { Text("Checking…").font(.system(size: 13)).foregroundStyle(SettingsInk.ink3) }
                    else if let checked = seat.inputs?.checkedAt, seat.pictures != .unchecked {
                        Text("Checked " + checked.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 13)).foregroundStyle(SettingsInk.ink3)
                    }
                }
                if !picturesProblem.isEmpty { Text(picturesProblem).font(.system(size: 13)).foregroundStyle(SettingsInk.warn).fixedSize(horizontal: false, vertical: true) }
                if let summary = store.guestToolSummary(seat.agent) {
                    Text(summary).font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func checkPictures(_ agent: String) {
        picturesProblem = ""; checkingPictures = agent
        Task { @MainActor in
            do { try await store.checkOpenRouterInputs(agent) } catch { picturesProblem = OpenRouterClient.problem(error) }
            checkingPictures = nil
        }
    }

    private func addRouter(_ who: String, sharing: OpenRouterRoomMember.Sharing, approved: [UUID]) {
        let outcome: String?? = store.inRoom(roomID) { () -> String? in
            do { try store.setOpenRouterRoomMember(who, included: true, sharing: sharing, approved: approved); return nil }
            catch { return error.localizedDescription }
        }
        switch outcome {
        case .none: problem = "This room can't change members right now."
        case .some(let message): problem = message ?? ""; if message == nil { addingRouter = nil }
        }
    }

    private func panelCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content, tag: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(title).font(.system(size: 15, weight: .semibold))
                ScopeChip(text: "This room only", kind: .thisRoom)
                if tag { EmptyView() }
            }
            content()
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsInk.cardRaised.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(SettingsInk.line, lineWidth: 1))
    }

    private func statusCard(now: Date) -> some View {
        let marker = inRoom ? store.roomMarker(agent, in: roomID, now: now) : nil
        let seat = store.roomSeat(agent, in: roomID)
        return panelCard("Status") {
            if let marker {
                RoomMarkerView(marker: marker, text: marker.roomLabel, font: .system(size: 16, weight: .semibold))
                Text(explanation(marker, seat: seat)).font(.system(size: 14)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) { actions(marker) }
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(cursor == "a:" ? SilkwireTheme.accent : .clear, lineWidth: 2).padding(-4).allowsHitTesting(false))
            } else {
                RoomMarkerView(marker: .off, text: "Not in this room", font: .system(size: 16, weight: .semibold))
                Text(ConversationStore.roomJoinDisclosure).font(.system(size: 14)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                Button("Add \(name) to this room") { change(included: true) }.settingsButton(.primary)
                    .disabled(locked || roomRecord.focusedAgent != nil)
            }
        }
    }

    private func explanation(_ marker: TeammateRoomMarker, seat: Seat?) -> String {
        let accountOK = account == .signedIn
        let tail = accountOK ? " Only this room is affected; the account is signed in." : ""
        switch marker {
        case .quiet(let minutes):
            let since = (seat?.lastEventAt).map { $0.formatted(date: .omitted, time: .shortened) } ?? "a while"
            return "No new output since \(since) (\(minutes) minutes). Long builds and checks can be quiet; stop the reply if it's stuck." + tail
        case .unconfirmed: return "The previous reply's outcome wasn't confirmed. Stop it before sending \(name) more." + tail
        case .replying: return "\(name) is replying here now."
        case .connecting: return "Connecting \(name) in this room…"
        case .ready: return "\(name) is connected here and ready."
        case .off: return "\(name) was turned off in this room. Other rooms are unchanged."
        case .notConnected:
            if account == .finishSetup { return "\(name) isn't set up yet. Finish setup in Settings › Teammates; that covers every room." }
            if account.needsAttention { return "Because \(name)'s account shows \u{201C}\(account.label)\u{201D}. That affects every room, so it's fixed in Settings, not here." }
            return seat?.message.isEmpty == false && seat?.message != "Not connected" ? seat!.message : "\(name) isn't connected in this room."
        }
    }

    @ViewBuilder private func actions(_ marker: TeammateRoomMarker) -> some View {
        switch marker {
        case .quiet, .replying:
            Button("Stop reply in this room") { store.stopTeammate(agent, in: roomID) }.settingsButton(marker == .replying ? .normal : .primary).disabled(locked)
        case .unconfirmed:
            Button("Stop previous reply in this room") { store.inRoom(roomID) { store.stopPrevious(agent) } }.settingsButton(.primary).disabled(locked || store.busy || store.connecting)
        case .ready:
            Button("New session in this room") { newSession() }.settingsButton(.primary)
                .disabled(locked || !store.canStartNewSession(agent, in: roomID))
                .help("\(name) starts fresh here. Room history and saved notes still come with each message; other rooms keep their sessions.")
            Button("Disconnect in this room") { store.inRoom(roomID) { store.disconnectAgent(agent) } }.settingsButton().disabled(locked || !store.canChangeConversation)
        case .connecting:
            ProgressView().controlSize(.small)
        case .off:
            Button("Add \(name) back to this room") { change(included: true) }.settingsButton(.primary).disabled(locked || !canChangeMembers)
        case .notConnected:
            if account.needsAttention {
                Button("Open \(name)'s account in Settings") { openSettings() }.settingsButton(.primary)
            } else {
                Button("Retry in this room") { store.retryTeammate(agent, in: roomID) }.settingsButton(.primary)
                    .disabled(locked || !store.hasDisconnectedSeat(agent, in: roomID) || (roomID != store.conversation.id && !store.paneRooms.contains(roomID)))
                Button("New session in this room") { newSession() }.settingsButton()
                    .disabled(locked || !store.canStartNewSession(agent, in: roomID))
            }
        }
    }

    // MARK: Model, effort and speed

    private var modelCard: some View {
        let saved = store.roomOverride(agent, in: room)
        let catalog = detail?.models ?? []
        let choices = TeamSettingsCatalog.choices(for: agent, detail: detail)
        let effective = store.effectiveSetting(agent, in: room)
        return panelCard("Model, effort and speed", content: {
            HStack(spacing: 8) {
                Text("For the next reply:").foregroundStyle(SettingsInk.ink2)
                Text(TeamSettingsCatalog.summary(effective, agent: agent, choices: choices)).fontWeight(.semibold)
            }.font(.system(size: 14.5))
            // No "Used for this reply" (Polish 4): the model a reply ran shows only on Teammates
            // ("Last reply"). The receipt is still stored on the message.
            TeammateChoicePickers(agent: agent, name: name, choices: choices, value: saved) { field, raw in
                store.setRoomOverride(raw, field, for: agent, in: room)
            }
            if !saved.isDefault, !TeamSettingsCatalog.isOpenClaw(agent) {
                HStack(alignment: .firstTextBaseline) {
                    Text("This room: " + TeammateDefaults.summary(saved, catalog: catalog, agent: agent)).font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Reset to default") { store.useAppDefault(nil, for: agent, in: room) }.settingsButton(small: true).disabled(locked)
                }
            }
            if let pick = store.legacyPreviewPick(agent, in: room) {
                Text(TeammateDefaults.previewPickNote(pick, catalog: catalog)).font(.system(size: 13)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("team.previewPick")
            }
            if !TeamSettingsCatalog.isOpenClaw(agent) {
                HStack(spacing: 4) {
                    Text("Set in Settings for every room.").foregroundStyle(SettingsInk.ink2)
                    Button("Change \(name)'s default…") { openSettings("defaultModel") }.buttonStyle(.link).foregroundStyle(SettingsInk.link)
                }.font(.system(size: 14))
            }
        })
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle().fill(SettingsInk.line).frame(height: 1)
            if OpenRouterSeat.owns(agent) {
                HStack(spacing: 6) {
                    Text("OpenRouter · pay per use · key and model apply to every room.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
                    Button("Manage in Settings") { openSettings() }.buttonStyle(.link).foregroundStyle(SettingsInk.link).font(.system(size: 13.5))
                }
            } else {
            HStack(spacing: 6) {
                AccountMarkerView(marker: account, font: .system(size: 13.5))
                Text("· Account · applies to every room.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
                Button("Manage in Settings") { openSettings() }.buttonStyle(.link).foregroundStyle(SettingsInk.link).font(.system(size: 13.5))
            }
            }
            if let permissions = store.guestToolSummary(agent) ?? (OpenRouterSeat.owns(agent) ? OpenRouterCitizen.limits : detail?.permissions) {
                Text("Permissions here: \(permissions). Not changed in this panel.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Actions

    private func newSession() {
        problem = ""
        store.startNewSession(agent, in: roomID) { failure in problem = failure ?? "" }
    }

    private func change(included: Bool) {
        let id = roomID, who = agent
        // An OpenRouter teammate joins only through the add sheet, after Jason confirms what
        // they will see. Every add path (button, Return) opens the sheet instead.
        if included, OpenRouterSeat.owns(who) { problem = ""; addingRouter = who; return }
        let outcome: String?? = store.inRoom(id) { () -> String? in
            do {
                if OpenRouterSeat.owns(who) { try store.setOpenRouterRoomMember(who, included: included) }
                else if RemoteTeammatePolicy.isRemote(who) { try store.setRemoteRoomMember(who, included: included) }
                else { try store.setLocalRoomMember(who, included: included) }
                return nil
            } catch { return error.localizedDescription }
        }
        switch outcome {
        case .none: problem = "This room can't change members right now."
        case .some(let message): problem = message ?? ""
        }
    }

    private func openSettings(_ section: String = "account") {
        SettingsNavigation.shared.show(.teammates, teammate: agent)
        SettingsNavigation.shared.spotlight = section
        store.connectionsPresented = true
        close()
    }

    // MARK: Keyboard

    /// True when keyboard focus is in this panel's own search field (a field editor whose text
    /// field sits inside the panel). The composer is never a field editor, so it never counts.
    private func searchHasFocus(_ window: NSWindow?) -> Bool {
        guard let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSView, let root = anchor.root else { return false }
        return field.isDescendant(of: root)
    }
    private func leaveSearch(_ window: NSWindow?) {
        searchFocused = false
        if searchHasFocus(window) { window?.makeFirstResponder(nil) }
    }

    /// Return: the status card's main action for the selected teammate, if it can run now.
    private func primaryAction() {
        guard !locked else { return }
        guard inRoom else { if canChangeMembers || roomRecord.roomMembers != nil { change(included: true) }; return }
        switch store.roomMarker(agent, in: roomID) {
        case .quiet: store.stopTeammate(agent, in: roomID)
        // Ready: nothing. Starting a new session sets one aside, so it takes a click.
        case .notConnected:
            if account.needsAttention { openSettings() }
            else if store.hasDisconnectedSeat(agent, in: roomID) { store.retryTeammate(agent, in: roomID) }
        case .off: change(included: true)
        default: break
        }
    }

    private func installKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { handle(event) } ? nil : event
        }
    }

    /// True when the panel used the key. The composer stays first responder behind the popover,
    /// so the panel holds keys while open and nothing types into the message behind it. A search
    /// field in the panel still gets its typing.
    private func handle(_ event: NSEvent) -> Bool {
        if let hostWindow, let window = event.window, window !== hostWindow, window !== hostWindow.parent { return false }
        if event.modifierFlags.contains(.command) { return TeamSettingsCatalog.panelHoldsCommand(event.charactersIgnoringModifiers) }
        // Only the panel's own search field gets typing; the composer behind it never does.
        let inSearch = searchHasFocus(event.window ?? hostWindow)
        if inSearch, event.keyCode != 53, event.keyCode != 48 { return false }
        let list = (members + outside).filter(matches)
        switch event.keyCode {
        case 53: close()
        // Return and Space act only when the ring is on the main action; on a teammate they do nothing.
        case 36, 76, 49: if cursor == "a:", list.contains(agent) { primaryAction() }
        case 48:
            // Tab stays inside the panel: teammates, then the selected teammate's main action.
            // Selection follows the ring onto a teammate, so they never point at different people.
            // No teammate shown (Find matched nobody): there is nothing to land on, and Return
            // must never act on someone selected earlier (Eve's review).
            guard !list.isEmpty else {
                if inSearch { leaveSearch(event.window ?? hostWindow) }
                cursor = nil
                return true
            }
            let stops = list.map { "t:" + $0 } + ["a:"]
            let next: String
            if inSearch {
                // Tab leaves the search field for real: keyboard focus moves out, so the field
                // gets nothing more, and the ring starts on the first teammate the search shows.
                leaveSearch(event.window ?? hostWindow)
                next = event.modifierFlags.contains(.shift) ? stops[stops.count - 1] : stops[0]
            } else {
                let index = cursor.flatMap(stops.firstIndex(of:)) ?? stops.firstIndex(of: "t:" + agent) ?? -1
                next = stops[(index + (event.modifierFlags.contains(.shift) ? -1 : 1) + stops.count) % stops.count]
            }
            cursor = next
            if next.hasPrefix("t:") { selected = String(next.dropFirst(2)); problem = "" }
        case 125, 126:
            if let index = list.firstIndex(of: agent), !list.isEmpty {
                selected = list[(index + (event.keyCode == 125 ? 1 : -1) + list.count) % list.count]; problem = ""
                cursor = "t:" + selected
            }
        default: break
        }
        return true
    }
}

/// Use default ◆────◇ Override for this room: a two-stop radio group.
struct DefaultOverrideSwitch: View {
    let override: Bool
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        HStack(spacing: 10) {
            stop(filled: !override)
            Text("Use default").fontWeight(override ? .regular : .semibold)
            ZStack(alignment: .leading) {
                Capsule().fill(SettingsInk.line2).frame(height: 3)
                if enabled { Capsule().fill(SettingsInk.selectedEdge).frame(width: override ? nil : 60, height: 3) }
            }.frame(minWidth: 40)
            Text("Override for this room").fixedSize().fontWeight(override ? .semibold : .regular)
            stop(filled: override)
        }
        // Disabled until wiring lands: grey throughout, no accent, so it never invites a click.
        .font(.system(size: 14.5)).foregroundStyle(enabled ? Color.primary : SettingsInk.ink3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(override ? "Override for this room, selected" : "Use default, selected")
        .accessibilityValue(enabled ? "Enabled" : "Unavailable")
    }
    private func stop(filled: Bool) -> some View {
        Image(systemName: filled ? "diamond.fill" : "diamond").font(.system(size: 13)).foregroundStyle(enabled ? SettingsInk.selectedEdge : SettingsInk.ink3)
    }
}

struct StalledReplyActions {
    let name: String
    let accountSignedIn: Bool
    let stop: () -> Void
    let openTeam: () -> Void
}

/// On a reply card: no new output for 10+ minutes in this room, and what to do about it here.
/// Quiet builds are normal; this says how long, factually, and offers Stop for this room only.
struct StalledReplyNote: View {
    let seat: Seat
    let actions: StalledReplyActions
    var body: some View {
        SilkwireClock { now in
            let quiet = now.timeIntervalSince(seat.lastEventAt ?? seat.startedAt ?? now)
            if quiet >= TeammateRoomMarker.quietAfter {
                VStack(alignment: .leading, spacing: 10) {
                    RoomMarkerView(marker: .quiet(minutes: Int(quiet / 60)), text: "No new output in this room for \(Int(quiet / 60)) min", font: .system(size: 15))
                    if actions.accountSignedIn {
                        Text("\(actions.name)'s account is signed in, so this is about this room only.").font(.system(size: 14))
                    }
                    HStack(spacing: 10) {
                        Button("Stop reply in this room", action: actions.stop).settingsButton(.primary)
                        Button("More in Team panel", action: actions.openTeam).settingsButton()
                    }
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(SettingsInk.warn.opacity(0.7), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])))
            }
        }
    }
}

/// Holds a view inside the Team panel; `root` is the panel's own hosting view.
final class PanelAnchor {
    weak var view: NSView?
    var root: NSView? {
        var current = view
        while let next = current?.superview {
            if String(describing: type(of: next)).contains("HostingView") { return next }
            current = next
        }
        return view?.window?.contentView
    }
}

struct PanelViewReader: NSViewRepresentable {
    let anchor: PanelAnchor
    func makeNSView(context: Context) -> NSView { let view = NSView(); anchor.view = view; return view }
    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}

