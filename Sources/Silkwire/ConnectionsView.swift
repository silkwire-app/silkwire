import SwiftUI

/// Settings › Teammates (redesign 4). One Settings sidebar: Teammates opens on the overview
/// (grouped by provider), and each teammate opens as its own page in the content pane with a
/// back control. Settings holds account-wide things and defaults only; anything that touches one
/// room lives in that room's Team panel. Sign-in, install and setup keep the calls Connections
/// always used.
struct TeammatesSettingsView: View {
    @ObservedObject var store: ConversationStore
    /// "all" is the overview; otherwise an agent ID. Owned by SettingsNavigation.
    @Binding var selected: String
    /// Opening this page checks connections, as opening Connections did. Tests pass false.
    var checksConnections = true
    @ObservedObject private var navigation = SettingsNavigation.shared
    @StateObject private var setup = NativeProviderSetup()
    /// The same consented "Install for me" setup uses.
    @StateObject private var installer = ConnectorInstaller()
    @State private var filter = TeammateFilter.all
    @State private var query = ""
    @State private var adding: AddKind?
    @State private var settingsWindow: NSWindow?
    @State private var editingRouter: OpenRouterSeat?
    /// Add a teammate (Dec 1 design): a page of tiles in place of the overview.
    @State private var addPage = false
    /// The keyboard row in the list (↑/↓ move, Return opens). Going back lands on the teammate left.
    @State private var cursor: String?
    @FocusState private var listFocused: Bool
    @AppStorage(UsageCheckInterval.storageKey, store: SilkwireDefaults.store) private var usageInterval = UsageCheckInterval.standard.rawValue

    enum TeammateFilter: Hashable { case all, attention }
    enum AddKind: String, Identifiable { case grok, remote, openRouter; var id: String { rawValue } }

    /// providers-1: only teammates the person added are listed (and counted), including one that
    /// signed out (it shows Reconnect). Provider found on this Mac but not added: not here.
    private var agents: [String] { store.addedTeammates }
    /// A teammate that left (a removed remote teammate) falls back to the overview.
    private var shown: String { selected == "all" || agents.contains(selected) ? selected : "all" }

    var body: some View {
        Group {
            if addPage {
                AddTeammatePage(store: store, back: { addPage = false }, perform: addTeammate)
            } else if shown == "all" { overview } else {
                TeammatePage(store: store, agent: shown, setup: setup, installer: installer, selected: $selected)
                    .id(shown)
                    .onDisappear { cursor = shown; listFocused = true }
            }
        }
        .background(PanelWindowReader { settingsWindow = $0 })
        .background(SettingsInk.page).accentTint()
        .onAppear { if checksConnections && !store.environment.remoteTest && ProcessInfo.processInfo.environment["SILKWIRE_ACCEPTANCE"]?.hasPrefix("design") != true { store.refreshConnections() } }
        .onAppear { installer.onInstalled = { [weak store] _ in store?.refreshConnections() } }
        .onAppear { if shown != selected { selected = shown } }
        .onChange(of: selected) { _, _ in addPage = false }
        .onChange(of: navigation.teammatesListToken) { _, _ in addPage = false }
        .onChange(of: navigation.addTeammatePending, initial: true) { _, pending in if pending { navigation.addTeammatePending = false; setup.cancel(); addPage = true } }
        .onChange(of: addPage) { _, showing in navigation.addingTeammate = showing }
        .onDisappear { navigation.addingTeammate = false }
        .onDisappear { installer.cancel(); setup.cancel() }
        // While Add teammate is open, its Grok card shows the consent inline (one sheet at a time).
        .sheet(item: Binding(get: { adding == nil ? installer.consent : nil }, set: { if $0 == nil { installer.decline() } })) { plan in
            InstallConsentView(plan: plan, install: { installer.confirm() }, cancel: { installer.decline() })
        }
        .sheet(item: $adding) { kind in
            if kind == .openRouter {
                OpenRouterSetupView(store: store, done: { adding = nil }, created: { settingsWindow?.orderOut(nil) })
            } else { VStack(alignment: .leading, spacing: 14) {
                if kind == .grok { GrokConnectionCard(store: store, signIn: setup, installer: installer) } else { RemoteOpenClawConnectionsView(store: store) }
                HStack { Spacer(); Button("Done") { adding = nil }.keyboardShortcut(.defaultAction) }
            }.padding(20).frame(width: 560) }
        }
        .sheet(item: $editingRouter) { seat in
            OpenRouterSetupView(store: store, existing: seat, done: { editingRouter = nil; refreshKeys() })
        }
        // An OpenRouter teammate's page is their setup sheet (key, model, name, job).
        .onAppear { openRouterPage(selected); refreshKeys() }
        .onChange(of: selected) { _, agent in openRouterPage(agent) }
    }

    // MARK: OpenRouter teammates

    @State private var keyStatus: [String: OpenRouterCitizen.KeyStatus] = [:]
    /// The Keychain is read once when the page opens (and after an edit), never while drawing.
    private func refreshKeys() {
        keyStatus = Dictionary(uniqueKeysWithValues: (store.preferences.openRouterSeats ?? []).map { ($0.agent, store.openRouterKeyStatus($0.agent)) })
    }
    private func openRouterPage(_ agent: String) {
        guard OpenRouterSeat.owns(agent), let seat = store.openRouterSeat(agent) else { return }
        selected = "all"; editingRouter = seat
    }
    /// OpenRouter teammates whose key is missing or couldn't be checked.
    private var routerAttention: Int { (store.preferences.openRouterSeats ?? []).filter { keyStatus[$0.agent] != nil && keyStatus[$0.agent] != .checked }.count }
    private var routers: [OpenRouterSeat] {
        guard filter == .all else { return (store.preferences.openRouterSeats ?? []).filter { keyStatus[$0.agent] != .checked && keyStatus[$0.agent] != nil && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) } }
        return (store.preferences.openRouterSeats ?? []).filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.model.localizedCaseInsensitiveContains(query) }
    }
    private func openRouterGroup(_ seats: [OpenRouterSeat]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("OpenRouter").font(.system(size: 13.5, weight: .medium)).foregroundStyle(SettingsInk.ink2)
                Spacer()
                Text("\(seats.count)").font(.system(size: 13)).foregroundStyle(SettingsInk.ink3)
            }.padding(.horizontal, 6)
            SettingsCard {
                ForEach(Array(seats.enumerated()), id: \.element.id) { index, seat in
                    openRouterRow(seat, divider: index < seats.count - 1)
                }
            }
        }
    }
    private func openRouterRow(_ seat: OpenRouterSeat, divider: Bool) -> some View {
        let rooms = store.openRouterRooms(seat.agent).map(\.title)
        let roomsText = rooms.isEmpty ? "No rooms" : rooms.joined(separator: ", ")
        let key = keyStatus[seat.agent]
        let last = store.openRouterLastReply(seat.agent) ?? ""
        return VStack(spacing: 0) {
            Button { editingRouter = seat } label: {
                HStack(spacing: 14) {
                    TeammateLogoAvatar(agent: seat.agent, name: seat.name, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(seat.name).font(.system(size: 15.5, weight: .medium)).lineLimit(1)
                        Text(verbatim: seat.model).font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).lineLimit(1).truncationMode(.middle)
                    }.frame(width: 184, alignment: .leading)
                    HStack(spacing: 6) {
                        Image(systemName: key == .checked ? "checkmark.circle.fill" : key == .missing ? "exclamationmark.circle" : "questionmark.circle")
                            .foregroundStyle(key == .checked ? SettingsInk.ok : SettingsInk.warn)
                        Text(key?.label ?? "Checking…")
                    }.font(.system(size: 14.5)).frame(width: 132, alignment: .leading)
                    Text(roomsText).font(.system(size: 14.5)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: last).font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).lineLimit(1).truncationMode(.middle).frame(width: 216, alignment: .leading)
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(SettingsInk.ink3)
                }
                .padding(.horizontal, 18).padding(.vertical, 13).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(seat.name), OpenRouter, \(seat.model). Account: \(key?.label ?? "checking"). Rooms: \(roomsText). Last reply: \(last.isEmpty ? "none yet" : last)")
            .accessibilityHint("Opens \(seat.name)'s settings")
            .accessibilityIdentifier("teammates.row.\(seat.agent)")
            if divider { Rectangle().fill(SettingsInk.line).frame(height: 1) }
        }
    }

    // MARK: Overview

    private var overview: some View {
        SilkwireClock { now in
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    overviewHeader(now: now)
                    keyCard
                    facts(now: now)
                    GroupChatOfferView(store: store)
                    tools(now: now)
                    if !visible(now: now).isEmpty || !routers.isEmpty { columnHeader.padding(.bottom, -8) }
                    ForEach(TeammateDirectory.groups(visible(now: now)), id: \.provider) { group in
                        providerGroup(group, now: now)
                    }
                    // OpenRouter teammates: the same rows as everyone else, under their provider.
                    if !routers.isEmpty { openRouterGroup(routers) }
                    if visible(now: now).isEmpty && routers.isEmpty {
                        // Nobody on the list yet (not a filter or search with no match): one clear way forward (CC1).
                        if TeammatesEmptyView.shows(listMembers: TeammatesEmptyView.listMembers(store), query: query, attentionOnly: filter == .attention) {
                            TeammatesEmptyView { setup.cancel(); addPage = true }
                        } else {
                            Text(filter == .attention ? "No teammate needs attention." : "No teammate matches \u{201C}\(query)\u{201D}.").foregroundStyle(SettingsInk.ink2).padding(.vertical, 8)
                        }
                    }
                    sidebarUsage
                    ConnectionHistoryCard(agent: nil)
                    if store.environment.remoteConnectionsEnabled { RemoteOpenClawConnectionsView(store: store) }
                }
                .padding(.horizontal, 28).padding(.top, 22).padding(.bottom, 28)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .focusable().focused($listFocused).focusEffectDisabled()
            .onKeyPress(keys: [.upArrow, .downArrow, .return]) { press in
                let rows = TeammateDirectory.groups(visible(now: now)).flatMap(\.agents)
                guard !rows.isEmpty else { return .ignored }
                if press.key == .return {
                    guard let cursor, rows.contains(cursor) else { return .ignored }
                    setup.cancel(); selected = cursor; return .handled
                }
                let index = cursor.flatMap(rows.firstIndex(of:)) ?? (press.key == .downArrow ? -1 : rows.count)
                let next = rows[min(max(index + (press.key == .downArrow ? 1 : -1), 0), rows.count - 1)]
                cursor = next; proxy.scrollTo("row." + next); return .handled
            }
            .onAppear { if let cursor { proxy.scrollTo("row." + cursor, anchor: .center) } }
            }
        }
    }

    private func overviewHeader(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Text("Teammates").font(SettingsPageTitle.font).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                if store.connectionsLoading { ProgressView().controlSize(.small) }
                Text(FuelGauge.checkedLabel(store.connectionsCheckedAt, now: now) + " · refreshes every 30 min while idle")
                    .font(.system(size: 13)).foregroundStyle(SettingsInk.ink2).lineLimit(1)
                Button("Check all again") { store.refreshConnections() }.settingsButton()
                    .disabled(store.connectionsLoading || setup.agent != nil)
                Button("Add a teammate") { setup.cancel(); addPage = true }
                    .buttonStyle(AddTeammateFilledButtonStyle())
                    .help("See every way to bring a teammate into your rooms.")
                    .accessibilityIdentifier("teammates.addTeammate")
            }
            Text("Sign-ins and default models live here and apply to every room. Anything that touches one room lives in that room's Team panel.")
                .font(.system(size: 14.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 560, alignment: .leading)
        }
    }

    private var keyCard: some View {
        HStack(spacing: 18) {
            Text("Key").fontWeight(.semibold)
            HStack(spacing: 7) {
                Image(systemName: "person.crop.square.fill").foregroundStyle(SettingsInk.ok)
                Text("Square: account (every room)")
            }
            HStack(spacing: 7) {
                Image(systemName: "circle.fill").foregroundStyle(SettingsInk.ok)
                Text("Round: status in one room")
            }
            ScopeChip(text: "Every room")
            ScopeChip(text: "This room only", kind: .thisRoom)
            Spacer(minLength: 0)
        }
        .font(.system(size: 13.5))
        .padding(.horizontal, 16).padding(.vertical, 11)
        .background(SettingsInk.card, in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(SettingsInk.line, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    private func facts(now: Date) -> some View {
        let all = agents
        let signedIn = all.filter { store.accountMarker($0) == .signedIn }.count
        let stuck = all.flatMap { agent in store.teammateRooms(agent, now: now).filter(\.marker.needsAttention).map { (agent, $0) } }
        return FlowRow(spacing: 10) {
            let markers = all.map(store.accountMarker)
            factChip(icon: AnyView(AccountMarkerView(marker: signedIn == all.count ? .signedIn : markers.contains { [.needsSignIn, .notInstalled].contains($0) } ? .needsSignIn : markers.contains(where: \.needsAttention) ? .couldNotCheck : .notChecked, showsText: false)),
                     text: "\(signedIn) of \(all.count) accounts signed in")
            ForEach(stuck, id: \.1.id) { item in
                factChip(icon: AnyView(RoomMarkerView(marker: item.1.marker, text: "")),
                         text: TeammateDirectory.stuckFact(name: names[item.0] ?? item.0, room: item.1))
            }
            if let lowest = TeammateDirectory.lowestUsage(store.connectionDetails, now: now) {
                factChip(icon: nil, text: lowest)
            }
        }
    }

    private func factChip(icon: AnyView?, text: String) -> some View {
        HStack(spacing: 8) {
            if let icon { icon }
            Text(text).font(.system(size: 14))
        }
        .padding(.horizontal, 13).padding(.vertical, 8)
        .background(SettingsInk.cardRaised.opacity(0.7), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(SettingsInk.line, lineWidth: 1))
    }

    private func tools(now: Date) -> some View {
        let attention = agents.filter { store.teammateNeedsAttention($0, now: now) }.count
        return HStack(spacing: 12) {
            if agents.count > 6 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(SettingsInk.ink3)
                    TextField("Find a teammate", text: $query).textFieldStyle(.plain)
                }
                .padding(.horizontal, 10).padding(.vertical, 6).frame(width: 240)
                .background(SettingsInk.field, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(SettingsInk.line2, lineWidth: 1))
            }
            SegmentedChoice(selection: $filter, options: [(.all, "All \(agents.count + (store.preferences.openRouterSeats?.count ?? 0))"), (.attention, "Needs attention \(attention + routerAttention)")])
                .accessibilityLabel("Show")
            Spacer(minLength: 0)
        }
    }

    private func visible(now: Date) -> [String] {
        agents.filter { agent in
            (filter == .all || store.teammateNeedsAttention(agent, now: now)) &&
            (query.isEmpty || (names[agent] ?? agent).localizedCaseInsensitiveContains(query) || TeammateDirectory.provider(agent).localizedCaseInsensitiveContains(query))
        }
    }

    private func providerGroup(_ group: (provider: String, agents: [String]), now: Date) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(group.provider).font(.system(size: 13.5, weight: .medium)).foregroundStyle(SettingsInk.ink2)
                Spacer()
                Text("\(group.agents.count)").font(.system(size: 13)).foregroundStyle(SettingsInk.ink3)
            }.padding(.horizontal, 6)
            SettingsCard {
                ForEach(Array(group.agents.enumerated()), id: \.element) { index, agent in
                    overviewRow(agent, now: now, last: index == group.agents.count - 1)
                }
            }
        }
    }

    private func overviewRow(_ agent: String, now: Date, last: Bool) -> some View {
        let name = names[agent] ?? agent
        let summary = TeammateSummary.rooms(store.teammateRooms(agent, now: now))
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
            Button { setup.cancel(); selected = agent } label: {
                HStack(spacing: 14) {
                    TeammateLogoAvatar(agent: agent, name: name, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.system(size: 15.5, weight: .medium)).lineLimit(1)
                        Text(TeammateDirectory.connection(agent)).font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).lineLimit(1)
                    }.frame(width: 184, alignment: .leading)
                    AccountMarkerView(marker: store.accountMarker(agent), font: .system(size: 14.5)).frame(width: 132, alignment: .leading)
                    RoomMarkerView(marker: summary.marker, text: summary.text, font: .system(size: 14.5)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    Text(TeammateDirectory.modelColumn(agent, lastReply: store.lastReplyModel(agent))).font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).lineLimit(1).frame(width: 172, alignment: .leading)
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(SettingsInk.ink3)
                }
                .padding(.horizontal, 18).padding(.vertical, 13).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(name), \(TeammateDirectory.connection(agent)). Account: \(store.accountMarker(agent).label). \(summary.text). Model: \(TeammateDirectory.modelColumn(agent, lastReply: store.lastReplyModel(agent)))")
            .accessibilityHint("Opens \(name)'s page")
            .accessibilityIdentifier("teammates.row.\(agent)")
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(cursor == agent && listFocused ? SettingsInk.selectedEdge : .clear, lineWidth: 2).padding(2))
            .id("row." + agent)
            if let fix = TeammateRowFix.of(store.accountMarker(agent)) {
                Button(fix.title) { rowFix(agent, fix) }
                    .settingsButton(fix == .reconnect ? .primary : .normal)
                    .disabled(setup.agent != nil || store.environment.agentTest || store.environment.remoteTest)
                    .help(fix == .reconnect ? "\(name) was signed in here before and isn't now. Sign in again; nothing else changes." : "Open \(name)'s page to finish setting up.")
                    .accessibilityIdentifier("teammates.row.\(agent).\(fix.rawValue)")
                    .padding(.trailing, 14)
            }
            }
            if !last { Rectangle().fill(SettingsInk.line).frame(height: 1) }
        }
    }

    /// providers-1: a row's Reconnect (an added teammate that worked here and is signed out now)
    /// opens its page and starts the same sign-in that page's own button starts: one click, one
    /// sign-in. Grok's goes through GrokSignInControls, so its saved-login check and warning apply.
    /// Finish setup only opens the page.
    private func rowFix(_ agent: String, _ fix: TeammateRowFix) {
        setup.cancel(); selected = agent
        guard fix == .reconnect else { return }
        if agent == "grok" { GrokSignInControls.perform(.signIn, setup: setup, store: store) }
        else if agent == "claude" || agent == "codex" { setup.signIn(agent) { [weak store] in store?.refreshConnections() } }
    }

    /// A tile on Add a teammate: open a page, or the same setup sheets the old Add menu opened.
    private func addTeammate(_ action: AddTeammateAction) {
        switch action {
        case .openPage(let agent): addPage = false; setup.cancel(); selected = agent
        case .setUpThisMac: addPage = false; setup.cancel(); selected = "eve"
        case .addGrok: adding = .grok
        case .connectAnotherComputer: adding = .remote
        case .addOpenRouter: adding = .openRouter
        case .chooseOpenClaw: break // the page's own OpenClaw choice handles this
        }
    }

    /// Column names over the list.
    private var columnHeader: some View {
        HStack(spacing: 14) {
            Text("Teammate").frame(width: 38 + 14 + 184, alignment: .leading)
            Text("Account").frame(width: 132, alignment: .leading)
            Text("Rooms").frame(maxWidth: .infinity, alignment: .leading)
            Text("Last reply").fixedSize().frame(width: 172, alignment: .leading)
            Color.clear.frame(width: 12, height: 1)
        }
        .font(.system(size: 12.5, weight: .medium)).foregroundStyle(SettingsInk.ink3)
        .padding(.horizontal, 19)
        .accessibilityHidden(true)
    }

    private var sidebarUsage: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionTitle(title: "Usage in the sidebar", scope: "App-wide")
            SettingsCard {
                SettingsCardRow(divider: false) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Check usage every").font(.system(size: 15))
                            Text("Silkwire reads each provider's plan usage on its own, without sending a message. The sidebar shows a meter for each provider you added once it reports one, the one with the least left first. Providers you haven't added are never asked. Refresh in the sidebar reads it now.").font(.system(size: 13)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 16)
                        Picker("Check usage every", selection: $usageInterval) {
                            ForEach(UsageCheckInterval.allCases) { choice in
                                Text(choice.title + (choice == .standard ? " (default)" : "")).tag(choice.rawValue)
                            }
                        }.pickerStyle(.menu).labelsHidden().fixedSize()
                    }
                }
            }
        }.padding(.top, 6)
    }
}

/// providers-1: the one fix an overview row offers beside its chevron. Reconnect only for a
/// teammate that worked here before (`accountMarker` says Needs sign-in only then for Claude and
/// Codex; Grok's says it after a sign-out); a never-finished setup says Finish setup.
enum TeammateRowFix: String, Equatable {
    case reconnect, finishSetup
    static func of(_ marker: TeammateAccountMarker) -> TeammateRowFix? {
        switch marker {
        case .needsSignIn: return .reconnect
        case .finishSetup, .notInstalled: return .finishSetup
        default: return nil
        }
    }
    var title: String { self == .reconnect ? "Reconnect" : "Finish setup" }
}

/// Provider grouping, plain-words columns and fact chips for the overview.
enum TeammateDirectory {
    static func provider(_ agent: String) -> String {
        switch agent {
        case "eve": return "OpenClaw"
        case "claude": return "Anthropic"
        case "codex": return "OpenAI"
        case "grok": return "SpaceXSI"
        default: return agent.hasPrefix("remote-") ? "OpenClaw" : "Other"
        }
    }
    static func connection(_ agent: String) -> String {
        switch agent {
        case "eve": return "Gateway on this Mac"
        case "claude": return "Claude Code"
        case "codex": return "Codex CLI · ChatGPT sign-in"
        case "grok": return "Grok Build helper"
        default: return agent.hasPrefix("remote-") ? "Remote gateway" : ""
        }
    }
    /// The overview's model column: the model the latest reply reported, unchanged.
    /// Empty when that reply has no model ("Last reply" is cleared).
    static func modelColumn(_ agent: String, lastReply: String? = nil, appDefault: RoomTeammateSetting = RoomTeammateSetting()) -> String {
        _ = (agent, appDefault)
        guard let lastReply, !lastReply.isEmpty else { return "" }
        return "Last reply: \(lastReply)"
    }

    private static let order = ["OpenClaw", "Anthropic", "OpenAI", "SpaceXSI"]
    static func groups(_ agents: [String]) -> [(provider: String, agents: [String])] {
        let grouped = Dictionary(grouping: agents, by: provider)
        return grouped.keys.sorted { (order.firstIndex(of: $0) ?? 99, $0) < (order.firstIndex(of: $1) ?? 99, $1) }
            .map { ($0, grouped[$0]!.sorted { (agents.firstIndex(of: $0) ?? 0) < (agents.firstIndex(of: $1) ?? 0) }) }
    }

    static func stuckFact(name: String, room: TeammateRoomStatus) -> String {
        switch room.marker {
        case .quiet(let minutes): return "\(name): no new output for \(minutes) min in \(room.title)"
        default: return "\(name)'s last reply in \(room.title) is unconfirmed"
        }
    }

    /// "Lowest usage: OpenAI, 71% left this week" from the reported meters, or nil.
    static func lowestUsage(_ details: [ConnectionDetail], now: Date) -> String? {
        var best: (provider: String, percent: Double, label: String)?
        for detail in details {
            for window in detail.usage {
                let presentation = AllowancePresentation(window: window, checkedAt: detail.checkedAt, now: now)
                guard let percent = presentation.percent, !presentation.stale else { continue }
                if best == nil || percent < best!.percent { best = (provider(detail.agent), percent, window.label) }
            }
        }
        guard let best else { return nil }
        return "Lowest usage: \(best.provider), \(Int(best.percent))% left (\(best.label.lowercased()))"
    }
}

/// A two-or-more-way segmented control drawn like the mockup, keyboard reachable as a radio group.
struct SegmentedChoice<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(Value, String)]
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { option in
                Button { selection = option.0 } label: {
                    Text(option.1).font(.system(size: 14)).foregroundStyle(selection == option.0 ? Color.primary : SettingsInk.ink2)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(selection == option.0 ? SettingsInk.card : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selection == option.0 ? SettingsInk.line2 : Color.clear, lineWidth: 1))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(selection == option.0 ? [.isSelected] : [])
            }
        }
        .padding(2)
        .background(SettingsInk.cardRaised, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(SettingsInk.line, lineWidth: 1))
    }
}

/// Lays children left to right, wrapping to new lines.
struct FlowRow: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { x = 0; y += line + spacing; line = 0 }
            x += size.width + spacing; line = max(line, size.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + line)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { x = bounds.minX; y += line + spacing; line = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing; line = max(line, size.height)
        }
    }
}
