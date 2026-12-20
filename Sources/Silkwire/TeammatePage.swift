import SwiftUI

/// One teammate's page in Settings › Teammates: Account, Default model, Usage, Permissions,
/// About this connection, Connection history. Everything here applies to every room; room
/// actions (retry, stop, add, remove, a room's own model) live in that room's Team panel.
struct TeammatePage: View {
    @ObservedObject var store: ConversationStore
    let agent: String
    @ObservedObject var setup: NativeProviderSetup
    @ObservedObject var installer: ConnectorInstaller
    @Binding var selected: String
    @ObservedObject private var navigation = SettingsNavigation.shared
    @State private var confirmingDisconnect = false
    @State private var report: ConversationStore.DisconnectReport?
    @State private var disconnecting = false
    @State private var nameDraft = ""
    @State private var nameProblem = ""
    @StateObject private var grokSetup = GrokConnectionSetup()
    @State private var highlighted: String?
    @ObservedObject private var pictures = TeammateAvatarPictures.shared
    @State private var avatarProblem: String?

    /// Tests and screenshots only: open this teammate's page with the Disconnect confirm showing.
    static var confirmingForScreenshots: String?
    private var name: String { names[agent] ?? agent }
    private var provider: String { TeammateDirectory.provider(agent) }
    private var detail: ConnectionDetail? { store.connectionDetails.first { $0.agent == agent } }
    private var account: TeammateAccountMarker { store.accountMarker(agent) }
    private var isRemote: Bool { RemoteTeammatePolicy.isRemote(agent) }
    private var installed: Bool {
        if let detail { return detail.installed }
        if agent == "eve" || isRemote { return true }
        return ProviderPaths.discover(agent == "grok" ? .grok : agent == "codex" ? .codex : .claude).executable != nil
    }
    private var unavailable: Bool { store.environment.remoteTest || setup.agent != nil || store.busy || store.connecting || store.storageError != nil }
    private var grokSignInLocked: Bool { unavailable || store.environment.agentTest || store.environment.remoteTest }
    /// grok-parity-1 fix: the Grok sign-in buttons this page shows and can press now: the warning's
    /// Cancel/Continue or Cancel sign-in in the account card while Grok's sign-in runs, else Sign in
    /// with Grok… where the page offers it (not signed in, Grok installed).
    private var grokSignInControls: [GrokSignInControl] {
        guard agent == "grok" else { return [] }
        if setup.agent == "grok" { return GrokSignInControls.shown(setup) }
        return account != .signedIn && installed && !grokSignInLocked ? [.signIn] : []
    }
    /// Teammates in overview order, for "1 of 5" and previous/next (which wrap around).
    private var order: [String] { TeammateDirectory.groups(store.addedTeammates).flatMap(\.agents) }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Rectangle().fill(SettingsInk.line).frame(height: 1)
            ScrollViewReader { proxy in
            ScrollView {
                SilkwireClock { now in
                    VStack(alignment: .leading, spacing: 14) {
                        header.padding(.bottom, 10)
                        accountSection.overlay(ring("account")).id("account")
                        defaultModelSection(now: now).overlay(ring("defaultModel")).id("defaultModel").padding(.top, 12)
                        usageSection(now: now).padding(.top, 12)
                        if !isRemote || detail?.permissions != nil { permissionsSection.padding(.top, 12) }
                        aboutConnection.padding(.top, 4)
                        ConnectionHistoryCard(agent: agent)
                    }
                    .padding(.horizontal, 40).padding(.top, 26).padding(.bottom, 30)
                    .frame(maxWidth: 900, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .onAppear { spotlight(proxy) }
            .onChange(of: navigation.spotlight) { _, _ in spotlight(proxy) }
            }
        }
        .onAppear { nameDraft = name; if Self.confirmingForScreenshots == agent { confirmingDisconnect = true } }
        .onDisappear { grokSetup.cancel() }
        .grokSignInTestSurface("Teammates › Grok page") { [self] in GrokSignInControls.actions(grokSignInControls, setup: setup, store: store) }
    }

    // MARK: Top bar and header

    private var topBar: some View {
        let index = order.firstIndex(of: agent) ?? 0
        return HStack(spacing: 10) {
            Button { setup.cancel(); selected = "all" } label: {
                HStack(spacing: 6) { Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold)); Text("Teammates") }
            }
            .settingsButton(.link).keyboardShortcut("[", modifiers: .command)
            .accessibilityLabel("Back to Teammates")
            Spacer()
            Text("\(index + 1) of \(order.count)").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
            Button { step(-1) } label: { Image(systemName: "chevron.left").frame(width: 14) }
                .settingsButton(small: true).keyboardShortcut(.upArrow, modifiers: .command)
                .accessibilityLabel("Previous teammate")
            Picker("Teammate", selection: Binding(get: { agent }, set: { setup.cancel(); selected = $0 })) {
                ForEach(TeammateDirectory.groups(agents), id: \.provider) { group in
                    Section(group.provider) { ForEach(group.agents, id: \.self) { Text(names[$0] ?? $0).tag($0) } }
                }
            }.labelsHidden().pickerStyle(.menu).frame(width: 200)
            Button { step(1) } label: { Image(systemName: "chevron.right").frame(width: 14) }
                .settingsButton(small: true).keyboardShortcut(.downArrow, modifiers: .command)
                .accessibilityLabel("Next teammate")
        }
        .padding(.horizontal, 30).padding(.vertical, 12)
        .background(SettingsInk.page)
    }

    /// A deep link from a room's Team panel: scroll to the section and outline it briefly.
    private func spotlight(_ proxy: ScrollViewProxy) {
        guard let section = navigation.spotlight else { return }
        navigation.spotlight = nil
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(section, anchor: .top) }
            highlighted = section
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { if highlighted == section { highlighted = nil } }
        }
    }
    private func ring(_ section: String) -> some View {
        RoundedRectangle(cornerRadius: 14).strokeBorder(highlighted == section ? SettingsInk.selectedEdge : .clear, lineWidth: 2).padding(-6).allowsHitTesting(false)
    }

    private func step(_ by: Int) {
        guard !order.isEmpty else { return }
        let index = order.firstIndex(of: agent) ?? 0
        setup.cancel()
        selected = order[(index + by + order.count) % order.count]
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 18) {
            TeammateLogoAvatar(agent: agent, name: name, size: 62)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.system(size: 28, weight: .bold)).accessibilityAddTraits(.isHeader)
                Text("\(provider) · \(TeammateDirectory.connection(agent))").font(.system(size: 14.5)).foregroundStyle(SettingsInk.ink2)
                avatarControls.padding(.top, 2)
            }
            Spacer()
            AccountMarkerView(marker: account, font: .system(size: 16))
        }
    }

    /// Polish 4: this teammate's own avatar picture. Saved for this teammate only, on this Mac only;
    /// never sent. Reset shows only when there's a picture to remove.
    private var avatarControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button("Change avatar…") {
                    guard let url = TeammateAvatarPictures.choose(for: name) else { return }
                    do { try pictures.change(agent, from: url); avatarProblem = nil } catch { avatarProblem = error.localizedDescription }
                }.settingsButton(small: true).accessibilityIdentifier("teammate.avatar.change")
                if pictures.picture(agent) != nil {
                    Button("Reset") {
                        do { try pictures.reset(agent); avatarProblem = nil } catch { avatarProblem = error.localizedDescription }
                    }.settingsButton(small: true).help("Go back to \(name)'s company mark").accessibilityIdentifier("teammate.avatar.reset")
                }
                Text("Only on this Mac. Never sent.").font(.system(size: 12.5)).foregroundStyle(SettingsInk.ink2)
            }
            if let avatarProblem { Text(avatarProblem).font(.system(size: 12.5)).foregroundStyle(SettingsInk.warn) }
        }
    }

    // MARK: Account

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionTitle(title: "Account", scope: "Every room")
            SettingsCard {
                SettingsCardRow {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            AccountMarkerView(marker: account, font: .system(size: 15.5, weight: .medium))
                            Text(accountExplanation).font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                        Spacer(minLength: 12)
                        if store.connectionsLoading { ProgressView().controlSize(.small) }
                        Button("Check again") { store.refreshConnections() }.settingsButton(small: true)
                            .disabled(store.connectionsLoading || setup.agent != nil)
                    }
                }
                if setup.agent == agent || (!setup.message.isEmpty && setup.agent == nil && account != .signedIn) {
                    SettingsCardRow {
                        HStack(alignment: .top) {
                            if setup.agent != nil && !setup.grokChoice { ProgressView().controlSize(.small) }
                            Text(setup.message).font(.system(size: 13.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            if setup.grokChoice { GrokReplaceChoice(store: store, setup: setup) }
                            else if setup.agent != nil { Button("Cancel sign-in") { setup.cancel() }.settingsButton(small: true) }
                        }
                    }
                }
                if agent == "grok" { grokNameRow } else if SeatNames.renamable.contains(agent) { seatNameRow }
                if isRemote { SettingsCardRow { RemoteOpenClawConnectionsView(store: store, only: agent, inSettings: true) } }
                fixOrDisconnectRow
            }
        }
    }

    private var accountExplanation: String {
        let checked = store.connectionsCheckedAt.map { " Checked \($0.formatted(date: .omitted, time: .shortened))." } ?? ""
        switch account {
        case .signedIn:
            let source = TeamSettingsCatalog.isOpenClaw(agent) ? "Your existing OpenClaw setup is confirmed. Gateway permissions are unchanged." : "Your existing \(provider) setup is confirmed. Signing in never sends a chat message."
            return source + checked
        case .needsSignIn: return "\(name)'s account is signed out. Sign in below; nothing is sent until you press Send in a room." + checked
        case .notInstalled: return "\(TeammateDirectory.connection(agent)) isn't on this Mac yet." + checked
        case .needsMacApproval: return "Allow Silkwire to read this teammate’s saved sign-in when macOS asks."
        case .noSavedSignIn: return "Use this teammate’s connection settings to complete sign-in on this Mac."
        case .couldNotCheck: return "The connector didn't confirm the account. That doesn't mean signed out: check again, or sign in." + checked
        case .otherAccountType: return "This account type isn't supported, and Silkwire never falls back to an API key." + checked
        case .notSetUp: return "Grok isn't set up yet. Connecting checks the helper and sign-in only."
        case .finishSetup: return installed ? "\(TeammateDirectory.connection(agent)) is installed, but \(name) hasn't been signed in here yet. Sign in below to finish setting up; nothing is sent until you press Send in a room." + checked : "\(TeammateDirectory.connection(agent)) isn't on this Mac yet. Install it below, then sign in to finish setting up \(name)." + checked
        case .notChecked: return "The account hasn't been checked yet."
        case .checking: return "Checking the account…"
        }
    }

    /// Claude and Codex can be renamed too (first-day tidy). The seat keeps its identity,
    /// color and history; its provider is still shown on this page.
    private var seatNameRow: some View {
        SettingsCardRow {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Name").font(.system(size: 15))
                        Text("Renaming keeps \(name)'s identity, color and history.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
                    }
                    Spacer(minLength: 12)
                    TextField("Teammate name", text: $nameDraft).textFieldStyle(.roundedBorder).frame(width: 200)
                    Button("Save name") {
                        let ok = store.renameTeammate(agent, to: nameDraft)
                        nameProblem = ok ? "" : store.nameRefusal(nameDraft, for: agent)
                    }.settingsButton(small: true).disabled(nameDraft.trimmingCharacters(in: .whitespaces).isEmpty || nameDraft == name)
                }
                if !nameProblem.isEmpty { Text(nameProblem).font(.system(size: 13)).foregroundStyle(SettingsInk.warn) }
            }
        }
    }
    /// Grok is the one teammate Silkwire can create here.
    private var grokNameRow: some View {
        SettingsCardRow {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Name").font(.system(size: 15))
                        Text("Renaming keeps \(name)'s identity and history.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
                    }
                    Spacer(minLength: 12)
                    TextField("Teammate name", text: $nameDraft).textFieldStyle(.roundedBorder).frame(width: 200)
                    Button(store.preferences.grok.created ? "Save name" : "Create Grok teammate") {
                        let ok = store.preferences.grok.created ? store.renameGrokTeammate(nameDraft) : store.createGrokTeammate(name: nameDraft)
                        nameProblem = ok ? "" : store.nameRefusal(nameDraft, for: "grok")
                    }.settingsButton(small: true).disabled(nameDraft.trimmingCharacters(in: .whitespaces).isEmpty || (store.preferences.grok.created && nameDraft == name))
                }
                if !nameProblem.isEmpty { Text(nameProblem).font(.system(size: 13)).foregroundStyle(SettingsInk.warn) }
            }
        }
    }

    @ViewBuilder private var fixOrDisconnectRow: some View {
        SettingsCardRow(divider: false) {
            VStack(alignment: .leading, spacing: 10) {
                if account == .signedIn || (TeamSettingsCatalog.isOpenClaw(agent) && !isRemote) {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Signed in through \(TeammateDirectory.connection(agent))").font(.system(size: 15))
                            Text("Silkwire never asks for your password or API key.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
                        }
                        Spacer(minLength: 12)
                        if TeamSettingsCatalog.isOpenClaw(agent) {
                            Link("Setup guide ↗", destination: URL(string: "https://docs.openclaw.ai/start/getting-started")!).font(.system(size: 13.5)).foregroundStyle(SettingsInk.link)
                        }
                        Button("Disconnect everywhere…") { confirmingDisconnect = true; report = nil }
                            .settingsButton(.danger, small: false)
                            .disabled(unavailable || store.liveRooms(of: agent).isEmpty)
                            .help(store.liveRooms(of: agent).isEmpty ? "\(name) isn't connected in any room right now." : "Ends \(name)'s session in every connected room.")
                    }
                    if confirmingDisconnect { disconnectConfirm }
                    if disconnecting { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Waiting for each room to confirm…").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2) } }
                    if let report { disconnectReport(report) }
                } else { signInFix }
            }
        }
    }

    private var disconnectConfirm: some View {
        let rooms = store.liveRooms(of: agent).map(\.title)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Disconnect \(name) everywhere?").font(.system(size: 15, weight: .semibold))
            Text(rooms.isEmpty ? "\(name) isn't connected in any room right now." :
                    "This ends \(name)'s session in \(rooms.count == 1 ? "1 room" : "\(rooms.count) rooms"): \(ListFormatter.localizedString(byJoining: rooms)). Conversations are kept, and the account stays signed in. To change one room only, use that room's Team panel.")
                .font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Disconnect everywhere") {
                    confirmingDisconnect = false; disconnecting = true; report = nil
                    store.disconnectEverywhere(agent) { result in report = result; disconnecting = false }
                }
                    .settingsButton(.danger).disabled(rooms.isEmpty || unavailable)
                Button("Cancel") { confirmingDisconnect = false }.settingsButton().keyboardShortcut(.cancelAction)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsInk.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(SettingsInk.danger.opacity(0.45), lineWidth: 1))
    }

    /// What actually happened, room by room: only confirmed rooms count as disconnected.
    private func disconnectReport(_ report: ConversationStore.DisconnectReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !report.disconnected.isEmpty {
                Text("Disconnected \(name) in \(ListFormatter.localizedString(byJoining: report.disconnected)). Conversations are kept.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
            }
            ForEach(report.stillConnected, id: \.title) { room in
                Text("Still connected in \(room.title): \(room.reason)").font(.system(size: 13.5)).foregroundStyle(SettingsInk.warn).fixedSize(horizontal: false, vertical: true)
            }
            if report.disconnected.isEmpty && report.stillConnected.isEmpty { Text("\(name) wasn't connected in any room.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2) }
        }.accessibilityElement(children: .combine)
    }

    /// When the account isn't signed in: the one primary fix, plus the setup guide.
    @ViewBuilder private var signInFix: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if agent == "grok" && installed {
                    // grok-parity-1: the same in-app Grok sign-in setup uses (`grok login --oauth`,
                    // confirmed through Grok's own helper). No room is reset and no other teammate is
                    // signed out; re-signing Grok itself asks first (GrokReplaceChoice).
                    Button(GrokSignInControl.signIn.rawValue) { GrokSignInControls.perform(.signIn, setup: setup, store: store) }
                        .settingsButton(.primary).disabled(grokSignInLocked)
                    Button("Connect Grok") { grokSetup.connect() }.settingsButton()
                        .disabled(grokSetup.state == .checking || setup.agent != nil || store.environment.agentTest || store.environment.remoteTest)
                    if grokSetup.state == .checking { ProgressView().controlSize(.small); Button("Cancel") { grokSetup.cancel() }.settingsButton(small: true) }
                    Link("Setup guide ↗", destination: URL(string: "https://docs.x.ai/build/overview")!).foregroundStyle(SettingsInk.link)
                } else if !installed, let plan = ConnectorInstallPlan.official(agent) {
                    let install = installer.state(agent)
                    if install.isActive {
                        ProgressView().controlSize(.small)
                        Button("Cancel install") { installer.cancel() }.settingsButton()
                    } else {
                        Button(install.isFailure || install == .cancelled ? "Try installing again…" : "Install for me…") { installer.request(agent) }
                            .settingsButton(.primary).disabled(installer.active != nil || unavailable)
                    }
                    Link("Installation guide ↗", destination: URL(string: agent == "codex" ? "https://developers.openai.com/codex/cli" : agent == "grok" ? "https://docs.x.ai/build/overview" : "https://code.claude.com/docs/en/setup")!).foregroundStyle(SettingsInk.link)
                    if let line = ConnectorInstallCopy.line(install, plan: plan) { Text(line).font(.system(size: 13)).foregroundStyle(SettingsInk.ink2) }
                } else if agent == "claude" || agent == "codex" {
                    Button(agent == "codex" ? "Sign in with ChatGPT…" : "Sign in with Claude…") {
                        setup.signIn(agent) { store.refreshConnections() }
                    }.settingsButton(.primary).disabled(unavailable || store.environment.agentTest)
                    Link("Setup guide ↗", destination: URL(string: agent == "codex" ? "https://developers.openai.com/codex/cli" : "https://code.claude.com/docs/en/setup")!).foregroundStyle(SettingsInk.link)
                }
            }
            if agent == "grok" {
                if !grokSetup.message.isEmpty { Text(grokSetup.message).font(.system(size: 13)).foregroundStyle(SettingsInk.ink2).textSelection(.enabled) }
            }
            Text("Silkwire never asks for your password or API key.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
        }
    }

    // MARK: Default model

    private func defaultModelSection(now: Date) -> some View {
        let rooms = store.teammateRooms(agent, now: now)
        return VStack(alignment: .leading, spacing: 10) {
            SettingsSectionTitle(title: "Default model", scope: "Every room, unless a room overrides it")
            SettingsCard {
                SettingsCardRow {
                    VStack(alignment: .leading, spacing: 10) {
                        TeammateChoicePickers(agent: agent, name: name, choices: TeamSettingsCatalog.choices(for: agent, detail: detail), value: store.appDefault(agent), sessionNote: TeammateDefaults.sentOnNextMessageEverywhere) { field, raw in
                            _ = store.setAppDefault(raw, field, for: agent)
                        }
                        if !TeamSettingsCatalog.isOpenClaw(agent), let reported = detail?.model, !reported.isEmpty, reported != "Grok Build default · not reported" {
                            Text("\(provider) reports: \(reported)" + (detail.map { [$0.effort, $0.speed].filter { !$0.isEmpty }.map { " · " + $0 }.joined() } ?? ""))
                                .font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).textSelection(.enabled)
                        }
                    }
                }
                SettingsCardRow(divider: false) { roomTree(rooms) }
            }
            Text("Retry, stop, add, remove and room overrides happen in each room's Team panel, so they can only ever touch that room.")
                .font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 620, alignment: .leading).padding(.leading, 2)
        }
    }

    /// The rooms hanging off the default: which follow it, which saved their own choice.
    private func roomTree(_ rooms: [TeammateRoomStatus]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(TeammateSummary.followed(rooms)).font(.system(size: 14.5, weight: .medium))
            if rooms.isEmpty {
                Text("\(name) isn't in any room yet. Add teammates to a room from its Team panel.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
            }
            ForEach(Array(rooms.enumerated()), id: \.element.id) { index, room in
                HStack(alignment: .center, spacing: 0) {
                    TreeConnector(last: index == rooms.count - 1).frame(width: 28)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(room.title).font(.system(size: 15, weight: .medium))
                        overrideChip(room)
                        // A pick saved by the old Team panel preview is kept and shown, never applied.
                        if let pick = store.legacyPreviewPick(agent, in: room.id) {
                            Text("Earlier preview pick, not in effect: " + TeammateDefaults.summary(pick, catalog: detail?.models ?? []))
                                .font(.system(size: 13)).foregroundStyle(SettingsInk.ink2)
                        }
                    }
                    Spacer(minLength: 16)
                    RoomMarkerView(marker: room.marker, text: room.marker.label, font: .system(size: 14.5)).frame(width: 220, alignment: .leading)
                    Button("Open in room") { open(room.id) }.settingsButton(.link)
                        .disabled(!store.canChangeConversation && room.id != store.conversation.id)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func overrideChip(_ room: TeammateRoomStatus) -> some View {
        let own = !room.override.isDefault
        let text = own ? "Own choice: " + TeammateDefaults.summary(room.override, catalog: detail?.models ?? [], agent: agent) : (room.marker == .off ? "Off in \(room.title)" : "Uses default")
        return Text(text).font(.system(size: 13))
            .padding(.horizontal, 9).padding(.vertical, 3)
            .foregroundStyle(own ? Color.primary : SettingsInk.ink2)
            .background(own ? SettingsInk.selected : SettingsInk.cardRaised.opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(own ? SettingsInk.selectedEdge : SettingsInk.line2, lineWidth: 1))
    }

    private func open(_ id: UUID) {
        if id != store.conversation.id { store.selectConversation(id) }
        if let main = NSApp.windows.first(where: { $0.identifier?.rawValue != UnifiedSettingsView.windowID && $0.canBecomeMain && $0.isVisible }) {
            main.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: Usage

    private func usageSection(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionTitle(title: "Usage", scope: "\(provider) account")
            SettingsCard {
                if let detail, !detail.usage.isEmpty {
                    ForEach(Array(detail.usage.enumerated()), id: \.offset) { index, window in
                        SettingsCardRow(divider: index < detail.usage.count - 1) { meter(window, detail: detail, now: now) }
                    }
                } else if let seat = store.usageBook.seat(agent), let reading = seat.reading {
                    // grok-parity-1: a seat whose connection check carries no meters (Grok) shows the
                    // Usage corner's own reading, dated, with its reset, like Claude's and Codex's.
                    let read = ConnectionDetail(agent: agent, installed: true, signedIn: true, account: reading.account, model: "", effort: "", speed: "", permissions: "",
                                                usage: reading.windows, models: [], note: nil, checkedAt: reading.readAt)
                    ForEach(Array(reading.windows.enumerated()), id: \.offset) { index, window in
                        SettingsCardRow(divider: true) { meter(window, detail: read, now: now) }
                    }
                    SettingsCardRow(divider: false) {
                        Text(["Checked " + UsageRow.when(reading.readAt, now: now), seat.failedAt.map { "couldn't refresh at " + UsageRow.when($0, now: now) + (seat.note.map { ": " + $0 } ?? "") }].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 13)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    SettingsCardRow(divider: false) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(store.usageBook.seat(agent)?.missedAt != nil ? (store.usageBook.seat(agent)?.note ?? "Couldn't refresh \(name) usage")
                                 : detail == nil ? (store.connectionsLoading ? "Checking…" : "Not checked yet") : (detail?.note?.isEmpty == false ? detail!.note! : TeamSettingsCatalog.usageFallback(for: agent))).font(.system(size: 15)).fixedSize(horizontal: false, vertical: true)
                            Text("A missing meter is not shown as 0% or 100%.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
                        }
                    }
                }
            }
        }
    }
    private func meter(_ window: UsageWindow, detail: ConnectionDetail, now: Date) -> some View {
        let presentation = AllowancePresentation(window: window, checkedAt: detail.checkedAt, now: now)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(window.label).font(.system(size: 15))
                Spacer()
                Text("\(Int((100 - window.remainingPercent).rounded()))% used · \(presentation.label)").font(.system(size: 14.5, weight: .medium))
            }
            if let percent = presentation.percent { ProgressView(value: percent, total: 100).tint(presentation.color) }
            if let reset = window.resetsAt, reset.isFinite {
                Text("Resets \(Date(timeIntervalSince1970: reset).formatted(date: .abbreviated, time: .shortened))").font(.system(size: 13)).foregroundStyle(SettingsInk.ink2)
            }
        }
    }

    // MARK: Permissions

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionTitle(title: "Permissions", scope: "Every room")
            SettingsCard {
                if let center = store.computer, !isRemote {
                    SettingsCardRow { ComputerControlSwitch(center: center, agent: agent, name: name) }
                }
                SettingsCardRow(divider: false) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Reported by the connector").font(.system(size: 15))
                            Text(detail?.permissions ?? "Not reported yet").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).textSelection(.enabled)
                        }
                        Spacer(minLength: 12)
                        Button("Ask me first list") { navigation.show(.permissions) }.settingsButton(.link)
                    }
                }
            }
        }
    }

    // MARK: About

    private var aboutConnection: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                if let detail {
                    Text(detail.account).font(.system(size: 13.5)).textSelection(.enabled)
                    if !detail.models.isEmpty {
                        Text("Reported model catalog: " + detail.models.map(\.name).joined(separator: " · ")).font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).textSelection(.enabled)
                    }
                    if let note = detail.note { Text(note).font(.system(size: 13.5)).foregroundStyle(SettingsInk.warn).textSelection(.enabled) }
                }
                if agent == "grok" {
                    Text("Image input requires the helper's advertised ACP capability; real support is unverified. Built-in tools remain unavailable. No Grok 4.7 selection or subscription entitlement is assumed.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                }
                Text("Connecting checks the helper and sign-in only. It creates no Project, teammate, room or provider session, and sends no prompt.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
            }.padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("About this connection").font(.system(size: 15, weight: .medium))
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        .background(SettingsInk.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(SettingsInk.line, lineWidth: 1))
    }
}

/// "<Name> may control this Mac": the same switch as Permissions › Computer control.
struct ComputerControlSwitch: View {
    @ObservedObject var center: ComputerControlCenter
    let agent: String
    let name: String
    var body: some View {
        Toggle(isOn: Binding(get: { center.settings.enabled(agent) }, set: { value in center.update { $0.enabledAgents[agent] = value } })) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(name) may control this Mac").font(.system(size: 15))
                Text("Same switch as Permissions › Computer control.").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
            }
        }.toggleStyle(SettingsSwitchStyle())
    }
}

/// The line that hangs each room off the default.
struct TreeConnector: View {
    let last: Bool
    var body: some View {
        GeometryReader { proxy in
            Path { path in
                let x: CGFloat = 8, mid = proxy.size.height / 2
                path.move(to: CGPoint(x: x, y: -6))
                path.addLine(to: CGPoint(x: x, y: last ? mid : proxy.size.height + 6))
                path.move(to: CGPoint(x: x, y: mid)); path.addLine(to: CGPoint(x: x + 14, y: mid))
            }.stroke(SettingsInk.selectedEdge.opacity(0.8), lineWidth: 1.5)
        }
        .accessibilityHidden(true)
    }
}
