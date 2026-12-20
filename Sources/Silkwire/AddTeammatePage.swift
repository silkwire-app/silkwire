import SwiftUI

// Settings › Teammates › Add a teammate (Jason and Claude's Dec 1 design, DesignTeammatesRedesign.swift
// "2. Add a teammate", rounds 2-3 at 33a3d13): one tile per way to connect, listed A–Z by company.
// Wired into the real app: every tile either does something today or shows as Future. Today's theme
// colors (SettingsInk); only the design's green Add button and account-badge colors are new.

/// The design's colors for this page (Jason, Dec 1): green "go" buttons (white text 5:1) and the
/// account badges (white check or ! on green, red or amber).
enum AddTeammateInk {
    static let green = Color(rgb: 0x1B7F46)
    static let red = Color(rgb: 0xC62828)
    static let amber = Color(rgb: 0xB26A00)
}

/// What the page needs to know about this team. Drawn from the store, or built directly in tests.
struct AddTeammateTeam: Equatable {
    /// Teammates on the team, by agent ID → display name.
    var names: [String: String]
    var grokCreated: Bool
    var localOpenClawAdded: Bool
    /// Remote OpenClaw teammates' agent IDs, in catalog order.
    var remoteOpenClaw: [String]
    var openRouterSeats: [String]
    /// Where this build can connect another OpenClaw computer and set up OpenRouter.
    var remoteAvailable: Bool
    var openRouterAvailable: Bool

    @MainActor init(store: ConversationStore) {
        var seats: [String: String] = [:]
        for agent in agents { seats[agent] = addTeammateSeatName(agent) }
        names = seats
        grokCreated = store.preferences.grok.created
        localOpenClawAdded = store.localOpenClawAdded
        remoteOpenClaw = agents.filter { RemoteTeammatePolicy.isRemote($0) }
        openRouterSeats = (store.preferences.openRouterSeats ?? []).map(\.name)
        remoteAvailable = store.environment.remoteConnectionsEnabled
        openRouterAvailable = store.environment.staging || store.environment.preview
    }

    init(names: [String: String], grokCreated: Bool, localOpenClawAdded: Bool, remoteOpenClaw: [String],
         openRouterSeats: [String], remoteAvailable: Bool, openRouterAvailable: Bool) {
        self.names = names; self.grokCreated = grokCreated; self.localOpenClawAdded = localOpenClawAdded
        self.remoteOpenClaw = remoteOpenClaw; self.openRouterSeats = openRouterSeats
        self.remoteAvailable = remoteAvailable; self.openRouterAvailable = openRouterAvailable
    }

    func name(_ agent: String) -> String { names[agent] ?? agent }
}

/// The global seat name (the struct's own `names` would shadow it).
private func addTeammateSeatName(_ agent: String) -> String { names[agent] ?? agent }

/// What a click on a tile (or on one of the OpenClaw choices) does.
enum AddTeammateAction: Equatable {
    case openPage(String)
    case addGrok
    case chooseOpenClaw
    case setUpThisMac
    case connectAnotherComputer
    case addOpenRouter
}

struct AddTeammateTile: Identifiable, Equatable {
    enum Kind: String, CaseIterable { case claude, hermes, codex, openClaw, openRouter, grok }
    enum State: Equatable {
        /// One seat, already on the team: "On your team: Claude" and a link to its page.
        case onTeam(agent: String)
        /// A green Add button. `onTeam` lists who's already here when more can be added.
        case add(AddTeammateAction, onTeam: [String])
        /// Not something Silkwire can connect yet. Never a button.
        case future(String)
    }
    let kind: Kind
    let name: String
    let via: String
    let logo: TeammateLogo?
    let adds: String
    let paid: String
    var symbol = "arrow.triangle.branch"
    let state: State
    var id: String { kind.rawValue }

    var buttonTitle: String? {
        guard case .add(_, let here) = state else { return nil }
        return here.isEmpty ? "Add \(name)" : "Add another"
    }
}

/// The two places an OpenClaw agent can run, offered after the OpenClaw tile.
struct AddTeammateOpenClawChoice: Identifiable, Equatable {
    enum Place: String { case thisMac, anotherComputer }
    let place: Place
    let title: String
    let detail: String
    let state: AddTeammateTile.State
    var id: String { place.rawValue }
    var buttonTitle: String? {
        guard case .add = state else { return nil }
        return place == .thisMac ? "Set up on this Mac" : "Connect another computer"
    }
}

enum AddTeammateCatalog {
    static let subscription = "Currently uses your subscription plan sign-in. API access coming soon."
    static let openSource = "Free and open source. You pick its model and pay that company."
    static let hermesWhy = "After OpenClaw on this Mac and on other computers is solid."
    static let remoteWhy = "Not in this version of Silkwire yet."
    static let openRouterWhy = "Not in this version of Silkwire yet."

    /// Every way to connect, A–Z by company or organization: Anthropic, Nous Research, OpenAI,
    /// OpenClaw, OpenRouter, SpaceXSI.
    static func tiles(_ team: AddTeammateTeam) -> [AddTeammateTile] {
        let claws = openClawChoices(team)
        let clawsHere = openClawTeam(team)
        let clawAdd = claws.first { if case .add = $0.state { return true } else { return false } }
        let clawState: AddTeammateTile.State
        if clawAdd != nil { clawState = .add(.chooseOpenClaw, onTeam: clawsHere) }
        else if team.localOpenClawAdded { clawState = .onTeam(agent: "eve") }
        else { clawState = .future(remoteWhy) }
        return [
            AddTeammateTile(kind: .claude, name: "Claude", via: "Claude Code · Anthropic", logo: .claude,
                            adds: "Careful thinking for code, writing and design reviews.", paid: subscription,
                            state: .onTeam(agent: "claude")),
            AddTeammateTile(kind: .hermes, name: "Hermes", via: "Hermes Agent · Nous Research", logo: nil,
                            adds: "A popular open-source agent that can run many different models.", paid: openSource,
                            symbol: "sparkles", state: .future(hermesWhy)),
            AddTeammateTile(kind: .codex, name: "Codex", via: "Codex CLI · OpenAI", logo: .openAI,
                            adds: "Fast builds, big code changes and sharp reviews.", paid: subscription,
                            state: .onTeam(agent: "codex")),
            AddTeammateTile(kind: .openClaw, name: "OpenClaw agent", via: "OpenClaw", logo: .openClaw,
                            adds: "An agent with its own memory and tools. Next, you choose: on this Mac, or on another computer.",
                            paid: openSource, state: clawState),
            AddTeammateTile(kind: .openRouter, name: "OpenRouter", via: "OpenRouter", logo: nil,
                            adds: "Models from many companies through one account.", paid: "Pay per use with an API key.",
                            state: team.openRouterAvailable ? .add(.addOpenRouter, onTeam: team.openRouterSeats) : .future(openRouterWhy)),
            AddTeammateTile(kind: .grok, name: "Grok", via: "Grok Build · SpaceXSI", logo: .grok,
                            adds: "Quick answers and a second opinion.", paid: subscription,
                            state: team.grokCreated ? .onTeam(agent: "grok") : .add(.addGrok, onTeam: []))
        ]
    }

    /// OpenClaw teammates on the team, by name: the one on this Mac first, then remote ones.
    static func openClawTeam(_ team: AddTeammateTeam) -> [String] {
        (team.localOpenClawAdded ? [team.name("eve")] : []) + team.remoteOpenClaw.map(team.name)
    }

    /// This Mac has one OpenClaw seat: set it up, or open it once it's yours. Another computer
    /// connects through the existing remote setup where this build has it.
    static func openClawChoices(_ team: AddTeammateTeam) -> [AddTeammateOpenClawChoice] {
        [AddTeammateOpenClawChoice(place: .thisMac, title: "On this Mac",
                                   detail: "Uses the OpenClaw gateway already running on this Mac. Name it and check its account on its page.",
                                   state: team.localOpenClawAdded ? .onTeam(agent: "eve") : .add(.setUpThisMac, onTeam: [])),
         AddTeammateOpenClawChoice(place: .anotherComputer, title: "On another computer",
                                   detail: "Connects to an OpenClaw gateway on another computer you own.",
                                   state: team.remoteAvailable ? .add(.connectAnotherComputer, onTeam: team.remoteOpenClaw.map(team.name)) : .future(remoteWhy))]
    }
}

/// The account, as a filled badge (Dec 1 design): green check = signed in; red ! = needs you;
/// amber ! = couldn't check; gray = not checked or not set up.
struct AddTeammateAccountBadge: View {
    let marker: TeammateAccountMarker
    static func look(_ marker: TeammateAccountMarker) -> (symbol: String, color: Color, filled: Bool) {
        switch marker {
        case .signedIn: return ("checkmark.circle.fill", AddTeammateInk.green, true)
        case .needsSignIn, .notInstalled: return ("exclamationmark.circle.fill", AddTeammateInk.red, true)
        case .couldNotCheck, .otherAccountType, .needsMacApproval, .noSavedSignIn: return ("exclamationmark.circle.fill", AddTeammateInk.amber, true)
        case .notSetUp, .finishSetup: return ("circle.dashed", SettingsInk.ink3, false)
        case .notChecked, .checking: return ("questionmark.circle", SettingsInk.ink3, false)
        }
    }
    var body: some View {
        let look = Self.look(marker)
        Group {
            if look.filled {
                Image(systemName: look.symbol).symbolRenderingMode(.palette).foregroundStyle(Color.white, look.color)
            } else {
                Image(systemName: look.symbol).foregroundStyle(look.color)
            }
        }
        .font(.system(size: 17, weight: .semibold))
        .help("Account: " + marker.label)
    }
}

/// The design's filled green button, as a real button.
struct AddTeammateFilledButtonStyle: ButtonStyle {
    var large = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: large ? 15 : 13.5, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
            .padding(.horizontal, large ? 20 : 14).padding(.vertical, large ? 9 : 6)
            .frame(maxWidth: large ? .infinity : nil)
            .background(AddTeammateInk.green.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 8))
            .opacity(enabled ? 1 : 0.5)
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// A company mark on its tile, or a dashed circle with a symbol when there's no mark.
struct AddTeammateLogo: View {
    let logo: TeammateLogo?
    var symbol = "arrow.triangle.branch"
    var size: CGFloat = 52
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        if let logo, let image = logo.image(dark: dark) {
            Image(nsImage: image).resizable().renderingMode(.original).interpolation(.high).scaledToFit()
                .frame(width: size * logo.scale, height: size * logo.scale)
                .frame(width: size, height: size)
                .background(Color(rgb: logo.tile(dark: dark)), in: Circle())
                .overlay(Circle().strokeBorder(SettingsInk.line2, lineWidth: 1))
        } else {
            Image(systemName: symbol).font(.system(size: size * 0.4, weight: .medium)).foregroundStyle(SettingsInk.ink2)
                .frame(width: size, height: size)
                .overlay(Circle().strokeBorder(SettingsInk.line2, style: StrokeStyle(lineWidth: 1.2, dash: [3, 2.5])))
        }
    }
}

/// "Eve and Hedy", each name in that teammate's own color.
@MainActor func addTeammateNames(_ list: [String], size: CGFloat, weight: Font.Weight = .regular) -> Text {
    var text = Text("")
    for (index, name) in list.enumerated() {
        let joiner = index == 0 ? "" : index == list.count - 1 ? " and " : ", "
        let colored = Text(name).foregroundColor(SilkwireTheme.identity(name)).fontWeight(.semibold)
        text = Text("\(text)\(joiner)\(colored)")
    }
    return text.font(.system(size: size, weight: weight))
}

/// Settings › Teammates › Add a teammate (onboarding-picker-1, Dec 13 2026): the same picker as
/// first-run setup. Pick one, then Set up runs that provider's existing flow (its page, the Grok
/// card or the OpenRouter sheet). Nothing is preselected here. OpenClaw agents keep their own row.
struct AddTeammatePage: View {
    @ObservedObject var store: ConversationStore
    var back: () -> Void
    var perform: (AddTeammateAction) -> Void
    @StateObject private var source: StoreProviderSetupSource
    @State private var providerTick = 0
    init(store: ConversationStore, back: @escaping () -> Void, perform: @escaping (AddTeammateAction) -> Void) {
        self.store = store
        self.back = back
        self.perform = perform
        _source = StateObject(wrappedValue: StoreProviderSetupSource(store: store))
    }
    @State private var choosingOpenClaw = false
    @State private var selection: Set<SetupProvider> = []
    private var team: AddTeammateTeam { AddTeammateTeam(store: store) }
    private var states: [SetupProvider: ProviderSetupState] {
        _ = providerTick
        return Dictionary(uniqueKeysWithValues: SetupProvider.allCases.map { ($0, source.state($0)) })
    }

    /// What Set up does for one provider, through the flows Teammates already has.
    static func action(_ provider: SetupProvider, team: AddTeammateTeam) -> AddTeammateAction? {
        switch provider {
        case .claude: return .openPage("claude")
        case .chatGPT: return .openPage("codex")
        case .grok: return team.grokCreated ? .openPage("grok") : .addGrok
        case .openRouter: return team.openRouterAvailable ? .addOpenRouter : nil
        }
    }
    static func buttonTitle(_ provider: SetupProvider, state: ProviderSetupState, appHere: Bool = false) -> String {
        if let seat = state.seats.first, provider != .openRouter { return "Open \(seat.name)'s page" }
        if provider == .openRouter && state.isReady { return "Add another OpenRouter teammate" }
        return SetupFlow.actionTitle(provider, state.isOnList ? .notFound : state, appHere: appHere)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Button(action: back) { Label("Teammates", systemImage: "chevron.left").font(.system(size: 13.5)).foregroundStyle(SettingsInk.link) }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("addTeammate.back")
                VStack(alignment: .leading, spacing: 6) {
                    Text("Add a teammate").font(SettingsPageTitle.font).accessibilityAddTraits(.isHeader)
                    Text("Pick who to bring into your rooms. You sign in with each company's own app; Silkwire never asks for your password.")
                        .font(.system(size: 14.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 600, alignment: .leading)
                }
                let states = self.states
                // Beta 16: a company already on the team shows "Trace is already on your team" and
                // can't be picked, unless another teammate can really be added (OpenRouter).
                let taken = TeammatePickerRules.onTeam(states)
                TeammatePicker(states: states, selection: $selection, single: true, onTeam: taken).disabled(states.values.contains(where: \.isBusy)).frame(maxWidth: 620, alignment: .leading)
                    .onChange(of: taken) { _, now in selection.subtract(now.keys) }
                if let provider = selection.first, taken[provider] == nil {
                    let action = Self.action(provider, team: team)
                    VStack(alignment: .leading, spacing: 6) {
                        let state = states[provider] ?? .checking
                        switch state {
                        case .connecting(let words), .waitingOnYou(let words):
                            Text(words)
                            HStack {
                                Button("Cancel") { source.cancel(provider) }
                                if case .waitingOnYou = state {
                                    Button("Continue") { source.continueChoice(provider) }
                                }
                            }
                        default:
                            if case .problem(let words) = state { Text(words) }
                            Button(Self.buttonTitle(provider, state: state, appHere: provider.agent.map(source.toolPresent) ?? false)) {
                                if provider != .openRouter && !state.isOnList {
                                    source.connect(provider)
                                } else if let action { perform(action) }
                            }
                            .buttonStyle(AddTeammateFilledButtonStyle(large: true)).frame(width: 300)
                            .disabled(action == nil || states.values.contains(where: \.isBusy))
                            .accessibilityIdentifier("addTeammate.setUp")
                        }
                        if action == nil { Text(AddTeammateCatalog.openRouterWhy).font(.system(size: 12.5)).foregroundStyle(SettingsInk.ink3) }
                    }
                }
                openClawRow.frame(maxWidth: 620, alignment: .leading)
            }
            .padding(.horizontal, SettingsPageMetrics.side).padding(.top, SettingsPageMetrics.top).padding(.bottom, SettingsPageMetrics.bottom)
            .frame(maxWidth: 1000, alignment: .topLeading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(SettingsInk.page)
        .onAppear { source.detect() }
        // Installed or removed while this page was open: it shows when the person comes back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in source.detect() }
        .onReceive(source.changed) { providerTick &+= 1 }
        .onDisappear { source.cancelPending() }
        .sheet(item: Binding(get: { source.installConsent }, set: { if $0 == nil { source.declineInstall() } })) { plan in
            InstallConsentView(plan: plan, install: { source.confirmInstall() }, cancel: { source.declineInstall() })
        }
        .sheet(isPresented: $choosingOpenClaw) {
            AddTeammateOpenClawSheet(store: store, team: team, cancel: { choosingOpenClaw = false }) { action in
                choosingOpenClaw = false; perform(action)
            }
        }
    }

    /// The OpenClaw agents already on the team (this Mac's first), by their names.
    static func openClawOnTeam(_ team: AddTeammateTeam) -> [String] {
        (team.localOpenClawAdded ? ["eve"] : []).map(team.name) + team.remoteOpenClaw.map(team.name)
    }
    /// OpenClaw agents are added here, after setup: on this Mac or on another computer.
    private var openClawRow: some View {
        HStack(alignment: .center, spacing: 12) {
            AddTeammateLogo(logo: .openClaw, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("OpenClaw agent").font(.system(size: 15, weight: .semibold))
                Text("An agent with its own memory and tools, on this Mac or another computer you own.").font(.system(size: 13)).foregroundStyle(SettingsInk.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                let here = Self.openClawOnTeam(team)
                if !here.isEmpty { Text("On your team: \(addTeammateNames(here, size: 13))").font(.system(size: 13)).foregroundStyle(SettingsInk.ink2) }
            }
            Spacer(minLength: 8)
            Button("Add an OpenClaw agent…") { choosingOpenClaw = true }.settingsButton()
                .accessibilityIdentifier("addTeammate.openClaw")
        }
        .padding(14)
        .background(SettingsInk.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(SettingsInk.line, lineWidth: 1))
    }
}

/// The bottom of a tile: Future, On your team (with the account badge), or the green Add button.
struct AddTeammateStateView: View {
    @ObservedObject var store: ConversationStore
    let state: AddTeammateTile.State
    let buttonTitle: String?
    let team: AddTeammateTeam
    var perform: (AddTeammateAction) -> Void

    var body: some View {
        switch state {
        case .future(let why):
            VStack(alignment: .leading, spacing: 6) {
                Text("Future").font(.system(size: 15, weight: .semibold)).foregroundStyle(SettingsInk.ink3)
                    .frame(maxWidth: .infinity).padding(.vertical, 9)
                    .background(SettingsInk.cardRaised.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                Text(why).font(.system(size: 12.5)).foregroundStyle(SettingsInk.ink3).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        case .onTeam(let agent):
            let name = team.name(agent)
            let marker = store.accountMarker(agent)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    AddTeammateAccountBadge(marker: marker)
                    onTeamLine(name)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .background(SettingsInk.cardRaised, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .ignore).accessibilityLabel("On your team: \(name). Account: \(marker.label)")
                Button("Open \(name)'s page") { perform(.openPage(agent)) }
                    .buttonStyle(.plain).font(.system(size: 12.5)).foregroundStyle(SettingsInk.link)
            }
        case .add(let action, let here):
            VStack(alignment: .leading, spacing: 6) {
                Button(buttonTitle ?? "Add") { perform(action) }.buttonStyle(AddTeammateFilledButtonStyle(large: true))
                if !here.isEmpty { alreadyHere(here) }
            }
        }
    }

    private func onTeamLine(_ name: String) -> Text {
        let lead = Text("On your team: ").font(.system(size: 14.5, weight: .medium)).foregroundColor(SettingsInk.ok)
        return Text("\(lead)\(addTeammateNames([name], size: 14.5, weight: .medium))")
    }

    private func alreadyHere(_ here: [String]) -> Text {
        let lead = Text("On your team: ").foregroundColor(SettingsInk.ink2)
        return Text("\(lead)\(addTeammateNames(here, size: 12.5))").font(.system(size: 12.5))
    }
}

/// After the OpenClaw tile: on this Mac, or on another computer. Cancel changes nothing.
struct AddTeammateOpenClawSheet: View {
    @ObservedObject var store: ConversationStore
    let team: AddTeammateTeam
    var cancel: () -> Void
    var perform: (AddTeammateAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                AddTeammateLogo(logo: .openClaw, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add an OpenClaw agent").font(.system(size: 18, weight: .semibold))
                    Text("Where does it run?").font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
                }
            }
            HStack(alignment: .top, spacing: 14) {
                ForEach(AddTeammateCatalog.openClawChoices(team)) { choice in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(choice.title).font(.system(size: 16, weight: .semibold))
                        Text(choice.detail).font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        AddTeammateStateView(store: store, state: choice.state, buttonTitle: choice.buttonTitle, team: team, perform: perform)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
                    .background(SettingsInk.card, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(SettingsInk.line, lineWidth: 1))
                }
            }
            HStack { Spacer(); Button("Cancel", action: cancel).settingsButton().keyboardShortcut(.cancelAction) }
        }
        .padding(22).frame(width: 640)
        .background(SettingsInk.page)
    }
}
