import SwiftUI
import AppKit

/// First-run setup (onboarding-picker-1, Dec 13 2026): Welcome → Your name → Add a teammate →
/// Connect → Your project (optional). One decision at a time on the left; the right side shows the
/// room coming together. Once someone is ready, Connect's one "Continue" leads to step 5, which offers
/// a Projects folder, an optional project name and an optional description, and ends in "Start
/// chatting": with nothing filled in, that needs no Project, folder or file grant (Dec 13 MacBook run). "Exit setup" closes setup for good (it stays closed after a relaunch);
/// anything else that ends the window (a crash, a forced quit) is an interruption, and setup
/// reopens where it was. Progress is saved in this app's own library (Setup/setup-state.json).
///
/// Provider detection, sign-in and list membership belong to the provider layer
/// (`ProviderSetupSource`, CC2's side). This window draws its states and calls its actions; it
/// never decides on its own that someone is connected. All Ready teammates join the
/// first room. Opening it sends nothing.
///
/// The person's name is saved as "Preferred name" in About You, the same field Settings edits.
struct SetupState: Codable, Equatable {
    /// "Exit setup" was chosen (older files: the earlier later-button). Setup doesn't open on its own again.
    var dismissed = false
    /// The picked providers (agent IDs: claude, codex, grok, openrouter).
    var teammates: [String] = []
    var picksEdited: Bool?
    var draftName: String?
    var folderChosen = false
    var projectsHomeReadGrant: ProjectFolder?
    var firstMessageSent = false
    var completed = false
    /// The step setup was last on, so it reopens there. Optional so older
    /// setup-state.json files (without it) still decode with their progress intact.
    var resumeStep: String?
    /// The optional project description (older files: the Project purpose draft).
    var projectPurpose: String?
    /// The optional project name from step 5.
    var projectName: String?
    /// Freeze membership at Continue. Recheck readiness on step 5, including after relaunch.
    var readyTeam: [String]?
    /// Names typed on Connect cards, by teammate ID ("claude", "codex", "grok", an OpenRouter
    /// seat ID), exactly as typed, kept until that teammate is on the list and has the name
    /// (SetupTeammateNames.swift). Never by provider.
    var teammateNames: [String: String]?
    /// The name typed on the OpenRouter card before OpenRouter's sheet made the teammate (and
    /// its seat ID); handed to that sheet's name field.
    var newOpenRouterName: String?
}

@MainActor final class SetupModel: ObservableObject {
    static let shared = SetupModel()
    /// Tests point this at a temporary folder.
    static var folderOverride: URL?
    static var folder: URL { folderOverride ?? WorkspaceEnvironment.current.library.appendingPathComponent("Setup", isDirectory: true) }
    static var stateURL: URL { folder.appendingPathComponent("setup-state.json") }

    @Published private(set) var state = SetupState()
    @Published private(set) var userName = ""
    /// The person's optional photo (About You/photo.png). Their first initial shows when there's none.
    @Published private(set) var photo: NSImage?
    @Published var presented = false

    init() { reload() }

    func reload() {
        if let data = try? Data(contentsOf: Self.stateURL), let saved = try? JSONDecoder().decode(SetupState.self, from: data) { state = saved } else { state = SetupState() }
        userName = AgentBriefing.loadProfile().preferredName.trimmingCharacters(in: .whitespacesAndNewlines)
        photo = UserPhoto.load()
    }
    func setPhoto(from url: URL) throws { try UserPhoto.save(from: url); photo = UserPhoto.load() }
    func removePhoto() throws { try UserPhoto.remove(); photo = nil }
    func reloadPhoto() { photo = UserPhoto.load() }

    /// What the app calls the person on screen. Never a hardcoded developer name.
    var displayName: String { userName.isEmpty ? "You" : userName }
    /// Label for a message author: the person's own messages show their chosen name.
    func label(for author: String) -> String { author == ReplyScroll.userAuthor ? displayName : TeammateAuthors.label(author) }

    /// Unfinished items for the sidebar reminder ("Finish setting up · N left"): a name, a
    /// teammate, and the first chat. A Project is optional, so it never counts.
    var remaining: Int {
        guard !state.completed else { return 0 }
        return [userName.isEmpty, state.teammates.isEmpty, true].filter { $0 }.count
    }
    /// Setup was opened and left unfinished (exited, or interrupted after the first step).
    /// "Finish setting up" appears only then: never before the first welcome.
    var startedUnfinished: Bool { !state.completed && (state.dismissed || state.resumeStep != nil) }
    var showsReminder: Bool { remaining > 0 && startedUnfinished && !presented }

    /// Where setup reopens. A saved step is honoured unless a required earlier answer is missing:
    /// a name for anything after "Your name", a picked teammate for anything after "Add a teammate".
    static func resume(_ state: SetupState, hasName: Bool) -> SetupStep {
        let saved = state.resumeStep.flatMap(SetupStep.init(key:))
        guard hasName else { return saved == .name ? .name : .welcome }
        guard let saved else { return state.teammates.isEmpty ? .team : .connect }
        if saved.rawValue > SetupStep.team.rawValue && state.teammates.isEmpty { return .team }
        return saved
    }

    /// Saves first and only then shows the change, so progress on screen always matches
    /// what will be there after a restart (Trace/Eve review). Returns false if saving failed.
    @discardableResult func update(_ change: (inout SetupState) -> Void) -> Bool {
        var next = state; change(&next)
        guard next != state else { return true }
        do { try Self.persist(next); state = next; return true } catch { return false }
    }
    static func persist(_ value: SetupState) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: stateURL, options: .atomic)
    }

    /// Setup's save (Beta name disclosure, Nov 28): setup has no sharing switch. A new library
    /// shares the name, as setup's line says; a library with a saved choice keeps it, so an
    /// existing choice never changes silently.
    func setName(_ raw: String) throws {
        try setName(raw, share: BetaNameDisclosure.savedSharing(AgentBriefing.systemFolder) ?? true)
    }
    /// Saves the name into About You with an explicit sharing choice (tests seed both kinds of library).
    func setName(_ raw: String, share: Bool) throws {
        let name = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        var profile = AgentBriefing.loadProfile()
        profile.preferredName = name
        profile.shareIntroduction = share
        try AgentBriefing.save(profile)
        userName = name
    }
    var sharesIntroduction: Bool { AgentBriefing.loadProfile().shareIntroduction }
    /// An existing library that keeps the name hidden: setup says so instead of the sharing line.
    var hidesName: Bool { BetaNameDisclosure.hidesName(AgentBriefing.systemFolder) }

    /// A brand-new library: no messages anywhere and setup never finished or exited.
    func shouldAutoPresent(_ store: ConversationStore) -> Bool {
        guard !state.completed, !state.dismissed, !store.environment.agentTest, !store.environment.remoteTest, !store.nameNoticeHeld,
              ProcessInfo.processInfo.environment["SILKWIRE_ACCEPTANCE"] == nil else { return false }
        return store.conversation.messages.isEmpty && store.conversations.allSatisfy { $0.messages.isEmpty }
    }
}

// MARK: - Design tokens (handoff section c)

enum SetupColors {
    static func dyn(_ dark: UInt32, _ light: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
    @ThemeColor(\.card, light: 0xFAFAFA) static var window
    @ThemeColor(\.sidebar, light: 0xF1F0F4) static var panel
    @ThemeColor(\.dark.controlCard, light: 0xFFFFFF) static var card
    @ThemeColor(\.dark.hover, light: 0xF4F3F7) static var cardHover
    @ThemeColor(\.dark.lineStrong, light: 0xE4E2EA) static var disabledFill
    @ThemeColor(\.border, light: 0xEFEEF3) static var badgeGrey
    @ThemeColor(\.selectedRow, light: 0xF4F1FE) static var cardSelected
    @ThemeColor(\.border, light: 0xE6E5EA) static var line
    @ThemeColor(\.dark.lineStrong, light: 0xCFCED6) static var line2
    @ThemeColor(\.dark.title, light: 0x1B1B1F) static var text
    @ThemeColor(\.dark.ink2, light: 0x52525B) static var text2
    @ThemeColor(\.secondaryInk, light: 0x6B6B75) static var text3
    @ThemeColor(\.dark.setupAccent, light: 0x6447DB) static var accent
    @ThemeColor(\.dark.setupInk, light: 0xFFFFFF) static var onAccent
    @ThemeColor(\.dark.linkOutline, light: 0x5B3FD0) static var accentText
    @ThemeColor(\.dark.setupSoft, light: 0xEEEAFD) static var accentSoft
    static let success = dyn(0x5BD08A, 0x1E7F46)
    static let successSoft = dyn(0x1D3326, 0xE1F4E8)
    static let warn = dyn(0xF2B65A, 0x9A5600)
    /// A chosen teammate who isn't connected yet: the dashed thread and its legend sample.
    static let pending = dyn(0x6FD6C4, 0x0F6F64)
    static let folder = dyn(0x7CC0FF, 0x1F6FB8)
    static let folderSoft = dyn(0x1E2E40, 0xE3F0FD)
    static func teammate(_ agent: String) -> (fg: Color, bg: Color) {
        switch agent {
        case "claude": return (dyn(0xF0A877, 0xA3501A), dyn(0x3A2A21, 0xFBE8DA))
        case "codex": return (dyn(0x6FD6C4, 0x0F6F64), dyn(0x1D3632, 0xDCF2EE))
        default: return (dyn(0xBBA8FF, 0x5B3FD0), dyn(0x2E2846, 0xECE7FD))
        }
    }
}

struct SetupTeammate: Identifiable, Equatable {
    let id: String
    let name: String
    let maker: String
    /// The picker's cards, by the names people know (TeammatePicker).
    static var all: [SetupTeammate] { SetupProvider.allCases.map(TeammatePickerRules.card) }
    /// Everyone the picture can draw: the picker's providers, plus OpenClaw (added after setup).
    static var cards: [SetupTeammate] { all + [SetupTeammate(id: "eve", name: "OpenClaw", maker: "An agent you set up yourself")] }
    /// The seat's own name where it has one (a renamed "Steve", a Grok named "Ace"); the
    /// provider's familiar name otherwise.
    var short: String {
        if id == "eve" { return names["eve"].flatMap { $0 == WorkspacePreferences().localOpenClawDisplayName ? nil : $0 } ?? "OpenClaw" }
        if id == "openrouter" || (id == "codex" && names[id] == SeatNames.defaults[id]) { return name }
        return names[id] ?? name
    }
}

enum SetupStep: Int, CaseIterable {
    case welcome, name, team, connect, project
    var label: String { ["Welcome", "Your name", "Add a teammate", "Connect", "Your project (optional)"][rawValue] }
    /// Saved name for the step. Stable even if steps are reordered later.
    var key: String { ["welcome", "name", "team", "connect", "project"][rawValue] }
    /// The five numbered steps. Step 5, the project, is optional: Start chatting there with
    /// nothing filled in opens a chat with no folder or file access.
    static let numbered: [SetupStep] = [.welcome, .name, .team, .connect, .project]
    /// Older setup files name steps that no longer exist: each reopens at the step that took its place.
    init?(key: String) {
        switch key {
        case "purpose": self = .team
        case "accounts", "hello": self = .connect
        case "folder": self = .project
        default:
            guard let step = SetupStep.allCases.first(where: { $0.key == key }) else { return nil }
            self = step
        }
    }
}

/// Pure helpers, kept separate so tests can check them without UI.
enum SetupCopy {
    // Beta 16 polish (Jason): the welcome card's words, exactly as given.
    static let welcomeTitle = "You and your agents.\nOne room. Or many."
    static let welcomeBody = "Bring your super intelligent agents together from different apps. Talk one on one, or let them collaborate."
    /// The one line on the welcome card that names anyone.
    static let welcomeProviders = "ChatGPT, Claude, Grok, and more."
    static let welcomeRoomsTitle = "Work in multiple rooms at once."
    static let welcomeRoomsBody = "Plan a product launch with one agent while three others build your website in another room."
    static let nameGreeting = "This is how your agents will greet you."
    /// Setup hasn't asked for anything else about the person yet, so this names only the name.
    static let nameSharing = "Your teammates and their model providers receive your name. You can change it any time in Settings."
    static let finishSettingUp = "Finish setting up"
    static let descriptionPrompt = "What should your agents know about this project?"
    /// `labels`: names chosen on the Connect cards, by teammate ID (teammate-names-1).
    /// `connected`: who is signed in and ready (the web's solid threads). Everyone else picked is
    /// named as "chosen" until they connect (Beta 16 polish). Nil lists everyone with you.
    static func caption(teammates: [String], folder: String?, labels: [String: String] = [:], connected: Set<String>? = nil) -> String {
        func name(_ id: String) -> String { labels[id] ?? SetupTeammate.cards.first { $0.id == id }?.short ?? TeammateAuthors.label(id) }
        let place = folder.map { " Projects folder: \($0)." } ?? ""
        guard !teammates.isEmpty else { return place }
        let joined = teammates.filter { connected?.contains($0) ?? true }.map(name)
        let chosen = teammates.filter { !(connected?.contains($0) ?? true) }.map(name)
        let team = list(["You"] + joined) + (chosen.isEmpty ? "" : ", with " + list(chosen) + " chosen")
        return team + ". You can add more teammates later." + place
    }
    static func cleanName(_ raw: String) -> String { String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)) }
}

// MARK: - Setup window

struct OnboardingView: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject var setup: SetupModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step: SetupStep = .welcome
    @State private var name = ""
    @State private var hidesName = false
    @State private var nameDetails = false
    @State private var picks: Set<SetupProvider> = []
    /// Picks the person made themselves: detection never changes them after that.
    @State private var picksTouched = false
    @State private var projectName = ""
    @State private var purpose = ""
    @State private var homeSelection: ProjectLocation?
    /// Setup was opened before and left unfinished: "Finish setting up" shows. Never on a first welcome.
    @State private var returning = false
    @State private var problem: String?
    /// "Exit setup" couldn't save; a second press closes anyway (setup may reopen).
    @State private var exitUnsaved = false
    /// Which "Details" fold-outs are open (one per card).
    @State private var folds: Set<String> = []
    @State private var showingRouter = false
    @StateObject private var source: StoreProviderSetupSource
    @State private var providerTick = 0
    /// Names typed on the Connect cards, by teammate ID (SetupState.teammateNames).
    @State private var teammateNames: [String: String] = [:]
    /// The OpenRouter card's name before its sheet makes the teammate (SetupState.newOpenRouterName).
    @State private var newRouterName: String?
    /// OpenRouter teammates when its sheet opened, to tell a save from a cancel.
    @State private var routerSeatsBefore = 0

    #if SILKWIRE_TEST_HARNESS
    /// Tests only: the sign-in tool, installer, installed check and provider layer setup uses, and a
    /// driver that calls the very actions the buttons call. Never compiled into an app build.
    static var testConnector: (@MainActor () -> SetupSignInConnector)?
    static var testInstaller: (@MainActor () -> ConnectorInstaller)?
    static var testInstalled: ((String) -> Bool)?
    static var testProviders: (@MainActor (ConversationStore) -> ProviderSetupSource)?
    static var testDriver: OnboardingTestDriver?
    /// Synthetic offscreen tests cannot ask the security-scoped bookmark service for user grants.
    static var testFolderBookmark: ((URL) throws -> Data)?
    #endif

    init(store: ConversationStore, setup: SetupModel) {
        self.store = store; self.setup = setup
        _source = StateObject(wrappedValue: Self.makeSource(store))
    }

    private static func makeSource(_ store: ConversationStore) -> StoreProviderSetupSource {
        #if SILKWIRE_TEST_HARNESS
        if let installed = testInstalled {
            return StoreProviderSetupSource(store: store, connector: testConnector?(), installer: testInstaller?(), scanner: {
                ProviderScan(claudeCode: installed("claude") ? "claude" : nil,
                             codexCLI: installed("codex") ? "codex" : nil,
                             grok: installed("grok") ? "grok" : nil)
            })
        }
        #endif
        return StoreProviderSetupSource(store: store)
    }

    private var signInOff: Bool { store.environment.agentTest || store.environment.remoteTest }
    private var providers: ProviderSetupSource {
        #if SILKWIRE_TEST_HARNESS
        if let make = Self.testProviders { return make(store) }
        #endif
        return source
    }
    private var states: [SetupProvider: ProviderSetupState] {
        _ = providerTick
        let source = providers
        return Dictionary(uniqueKeysWithValues: SetupProvider.allCases.map { ($0, source.state($0)) })
    }
    private var pickedInOrder: [SetupProvider] {
        #if SILKWIRE_TEST_HARNESS
        if let order = Self.testDriver?.order { return order.filter(picks.contains) }
        #endif
        return SetupProvider.allCases.filter(picks.contains)
    }
    private var plan: SetupConnectPlan {
        SetupFlow.connectPlan(selected: pickedInOrder, states: states, routerCount: store.preferences.openRouterSeats?.count ?? 0)
    }
    private var seats: [ProviderSeat] {
        let ready = plan.seats
        guard step == .project, let team = setup.state.readyTeam else { return ready }
        return ready.filter { team.contains($0.agent) }
    }
    /// Providers whose official app the provider layer's latest look found on this Mac.
    private var appsHere: Set<SetupProvider> {
        _ = providerTick
        guard let source = providers as? StoreProviderSetupSource else { return [] }
        return Set(SetupProvider.allCases.filter { $0.agent.map(source.toolPresent) ?? false })
    }
    private var showsDescription: Bool { !projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                // Beta 16 polish: Add a teammate uses Connect's tighter top, and a shorter bottom so its
                // last line (OpenClaw) sits fully above the divider with room to breathe.
                ScrollView { content.padding(.horizontal, 56).padding(.top, step == .connect || step == .team ? 30 : 44).padding(.bottom, step == .team ? 8 : 20).frame(maxWidth: .infinity, alignment: .leading) }
                Rectangle().fill(SetupColors.line).frame(height: 1)
                footer.frame(height: step == .connect ? 94 : 76).padding(.horizontal, 24)
            }
            .frame(width: 580).background(SetupColors.window)
            Rectangle().fill(SetupColors.line).frame(width: 1)
            roomPane.frame(width: 379).background(SetupColors.panel)
        }
        .frame(width: 960, height: 640)
        .foregroundStyle(SetupColors.text)
        .onAppear(perform: begin)
        .onDisappear { source.cancelPending() }
        .sheet(item: Binding(get: { providers.installConsent }, set: { if $0 == nil { providers.declineInstall() } })) { plan in
            InstallConsentView(plan: plan, install: { providers.confirmInstall() }, cancel: { providers.declineInstall() })
        }
        .onReceive(providers.changed) { _ in providerTick &+= 1 }
        .sheet(isPresented: $showingRouter) {
            OpenRouterSetupView(store: store, model: routerModel(), createRoom: false, done: { showingRouter = false; routerSheetClosed() })
        }
        .onChange(of: name) { _, value in
            if step == .name { setup.update { $0.draftName = String(value.prefix(80)) } }
        }
        .onChange(of: projectName) { _, value in
            if step == .project { setup.update { $0.projectName = String(value.prefix(80)) } }
        }
        .onChange(of: purpose) { _, value in
            if step == .project { setup.update { $0.projectPurpose = SetupCopy.cleanPurpose(value) } }
        }
        .onExitCommand { if step != .welcome { back() } }
        // Something installed or removed while setup was open shows when the person comes back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in redetect() }
        .silkwireAppearance()
    }

    private func begin() {
        setup.reload()
        let saved = setup.state
        returning = setup.startedUnfinished
        homeSelection = store.preferences.projectsHome
        name = saved.draftName ?? setup.userName
        purpose = saved.projectPurpose ?? ""
        projectName = saved.projectName ?? ""
        teammateNames = saved.teammateNames ?? [:]
        newRouterName = saved.newOpenRouterName
        hidesName = setup.hidesName
        let savedPicks = Set(saved.teammates.compactMap(SetupProvider.init(rawValue:)))
        picksTouched = saved.picksEdited ?? !savedPicks.isEmpty
        picks = savedPicks
        providers.detect()
        preselectIfUntouched()
        // A name chosen before an interruption reaches its teammate once they are on the list.
        applyNames()
        step = SetupModel.resume(saved, hasName: !setup.userName.isEmpty)
        // Back in setup: an earlier Exit no longer holds. If this window is interrupted now, it reopens.
        if saved.dismissed { setup.update { $0.dismissed = false } }
        #if SILKWIRE_TEST_HARNESS
        if let driver = Self.testDriver { register(driver) }
        #endif
    }

    /// Looks at this Mac again (files only: nothing runs, nothing is written): when the app becomes
    /// active and when the person reaches Add a teammate or Connect. The provider layer also looks
    /// again before it offers to install anything.
    private func redetect() {
        providers.detect()
        preselectIfUntouched()
    }
    /// Setup only: what was found on this Mac starts picked, until the person changes the picks.
    private func preselectIfUntouched() {
        guard !picksTouched else { return }
        let found = TeammatePickerRules.preselected(states, context: .setup)
        if found != picks { setPicks(found, touched: false) }
    }
    /// Picks are saved as they change, so an interruption keeps them.
    private func setPicks(_ next: Set<SetupProvider>, touched: Bool) {
        picks = next
        if touched { picksTouched = true }
        let ids = SetupProvider.allCases.filter(next.contains).map(\.rawValue)
        setup.update { $0.teammates = ids; $0.picksEdited = picksTouched }
    }

    #if SILKWIRE_TEST_HARNESS
    /// Hands the test the same actions the controls call, and what the window shows.
    private func register(_ driver: OnboardingTestDriver) {
        driver.primary = { primary() }
        driver.back = { back() }
        driver.exit = { exitSetup() }
        driver.setName = { name = $0 }
        driver.setProjectName = { projectName = $0 }
        driver.setPurpose = { purpose = $0 }
        driver.show = { step = $0 }
        driver.toggle = { provider in
            var next = picks
            if next.contains(provider) { next.remove(provider) } else { next.insert(provider) }
            setPicks(next, touched: true)
        }
        driver.setUp = { provider in setUp(provider) }
        driver.cancel = { provider in providers.cancel(provider) }
        driver.continueChoice = { provider in providers.continueChoice(provider) }
        driver.useFolder = { url in useFolder(url) }
        driver.confirmInstall = { providers.confirmInstall() }
        driver.declineInstall = { providers.declineInstall() }
        driver.setTeammateName = { key, value in setTeammateName(key, value) }
        driver.routerSheetName = { routerModel().name }
        driver.routerSheetDone = { routerSheetClosed() }
        driver.read = {
            OnboardingTestDriver.Reading(step: step, eyebrow: eyebrow, primaryTitle: primaryTitle, primaryEnabled: !primaryDisabled, reason: primaryReason,
                                         secondaryTitles: secondaryTitles, name: name, picks: picks, states: states,
                                         projectName: projectName, purpose: purpose, showsDescription: showsDescription,
                                         selectedFolder: homeSelection?.url, problem: problem,
                                         nameFields: Dictionary(uniqueKeysWithValues: nameKeys.map { ($0, shownName($0)) }),
                                         givenNames: nameVerdicts.mapValues(\.name), nameProblems: nameVerdicts.compactMapValues(\.problem),
                                         caption: SetupCopy.caption(teammates: shownTeam, folder: step == .project ? homeSelection?.url.lastPathComponent : nil, labels: nameLabels, connected: Set(seats.map(\.agent))),
                                         heading: connectHeading)
        }
    }
    #endif

    // MARK: Steps

    @ViewBuilder private var content: some View {
        Group {
            switch step {
            case .welcome: welcome
            case .name: nameStep
            case .team: teamStep
            case .connect: connectStep
            case .project: projectStep
            }
        }
        .id(step)
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(x: 8)))
    }

    private func heading(_ text: String, size: CGFloat = 30) -> some View {
        Text(text).font(.system(size: size, weight: .medium, design: .serif)).fixedSize(horizontal: false, vertical: true)
    }
    private func body(_ text: String) -> some View {
        Text(text).font(.system(size: 14.5)).lineSpacing(5).foregroundStyle(SetupColors.text2).fixedSize(horizontal: false, vertical: true)
    }
    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(SetupColors.text3).fixedSize(horizontal: false, vertical: true)
    }
    @ViewBuilder private var problemLine: some View {
        if let problem { Text(problem).font(.system(size: 12.5)).foregroundStyle(SetupColors.warn).fixedSize(horizontal: false, vertical: true) }
    }
    /// The small line above each step. "Finish setting up" only when the person came back.
    private var eyebrow: String {
        let place: String
        if let index = SetupStep.numbered.firstIndex(of: step) { place = "STEP \(index + 1) OF \(SetupStep.numbered.count) · \(step.label.uppercased())" }
        else { place = step.label.uppercased() }
        return returning ? SetupCopy.finishSettingUp.uppercased() + " · " + place : place
    }
    private var stepper: some View { stepper(below: 26) }
    private func stepper(below: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(eyebrow).font(.system(size: 11, weight: .semibold)).tracking(0.9).foregroundStyle(SetupColors.text3)
            HStack(spacing: 6) {
                ForEach(SetupStep.numbered, id: \.self) { s in Capsule().fill(s.rawValue <= step.rawValue ? SetupColors.accent : SetupColors.line2).frame(height: 4) }
            }
        }.padding(.bottom, below).accessibilityElement(children: .combine)
    }

    /// Beta 16 polish: the welcome card in Jason's words. Fits the fixed 960 × 640 setup window
    /// with no scrolling and no shrunken text (OnboardingWelcomeFitTests measures it in every theme).
    private var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(returning ? SetupCopy.finishSettingUp.uppercased() : "SILKWIRE").font(.system(size: 13, weight: .light)).tracking(returning ? 2 : 5).foregroundStyle(SetupColors.text2)
            heading(SetupCopy.welcomeTitle, size: 40)
            VStack(alignment: .leading, spacing: 8) {
                body(SetupCopy.welcomeBody)
                Text(SetupCopy.welcomeProviders).font(.system(size: 14.5, weight: .medium)).foregroundStyle(SetupColors.text).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(SetupCopy.welcomeRoomsTitle).font(.system(size: 15, weight: .semibold)).foregroundStyle(SetupColors.text).fixedSize(horizontal: false, vertical: true)
                body(SetupCopy.welcomeRoomsBody)
            }
            VStack(alignment: .leading, spacing: 10) {
                promise("person.crop.circle.badge.checkmark", "Sign in with accounts you already have")
                promise("clock", "A few minutes to set up")
            }.padding(.top, 2)
            Text("Created by Jason Armstrong · Open source").font(.system(size: 12)).foregroundStyle(SetupColors.text3).padding(.top, 4)
            problemLine
        }
    }
    private func promise(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).frame(width: 30, height: 30).background(SetupColors.accentSoft, in: RoundedRectangle(cornerRadius: 8)).foregroundStyle(SetupColors.accentText).accessibilityHidden(true)
            Text(text).font(.system(size: 14))
        }
    }

    private var nameStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            stepper
            heading("What should we call you?")
            body(SetupCopy.nameGreeting)
            TextField("Type it here", text: $name)
                .textFieldStyle(.plain).font(.system(size: 18))
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 10)
                .background(SetupColors.card, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(SetupColors.line2))
                .onSubmit(primary)
                .accessibilityLabel("Your name")
            Text("Your real name, a nickname or your hacker handle. Your call.").font(.system(size: 12.5)).foregroundStyle(SetupColors.text2)
            // A library that already chose to hide the name keeps its own line (Beta name disclosure).
            if hidesName {
                Text(BetaNameDisclosure.setupHiddenLine).font(.system(size: 13)).foregroundStyle(SetupColors.text2).fixedSize(horizontal: false, vertical: true)
                SetupFoldOut(expanded: $nameDetails) { Text(BetaNameDisclosure.setupHiddenDetails) }
            } else {
                Text(SetupCopy.nameSharing).font(.system(size: 13)).foregroundStyle(SetupColors.text2).fixedSize(horizontal: false, vertical: true)
            }
            photoRow.padding(.top, 6)
            problemLine
        }
    }
    /// Optional photo for the middle of the picture and the sidebar. The first initial otherwise.
    private var photoRow: some View {
        HStack(alignment: .center, spacing: 12) {
            UserAvatar(name: SetupCopy.cleanName(name).isEmpty ? "You" : SetupCopy.cleanName(name), photo: setup.photo, size: 44)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 12) {
                    Button(setup.photo == nil ? "Add a photo" : "Change photo") { pickPhoto() }.buttonStyle(SetupSecondaryButtonStyle(compact: true))
                    if setup.photo != nil { Button("Remove photo") { removePhoto() }.buttonStyle(SetupLinkButtonStyle()).font(.system(size: 12.5)) }
                }
                Text("Optional. It stays on this Mac and only you see it. Your first initial shows without one. Change it any time in Settings.")
                    .font(.system(size: 12)).foregroundStyle(SetupColors.text3).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private func pickPhoto() {
        guard let url = UserPhoto.choose() else { return }
        do { try setup.setPhoto(from: url); problem = nil } catch { problem = error.localizedDescription }
    }
    private func removePhoto() {
        do { try setup.removePhoto(); problem = nil } catch { problem = "Couldn't remove the photo. Try again." }
    }

    private var teamStep: some View {
        let states = self.states
        let nothingFound = !states.values.contains { $0 == .checking } && TeammatePickerRules.preselected(states, context: .setup).isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            stepper(below: 16)
            heading("Add a teammate")
            body("Pick who you'd like to work with. You can pick more than one, and add more later from Teammates.")
            if nothingFound { note("Nothing was found on this Mac yet. Pick anyone here and set them up on the next step.") }
            TeammatePicker(states: states, selection: Binding(get: { picks }, set: { setPicks($0, touched: true) }))
            // Beta 16 polish: room to breathe between this line and the footer's divider.
            note("OpenClaw agents can be added from Teammates after setup.").padding(.bottom, 12)
            problemLine
        }
    }

    private var connectStep: some View {
        let states = self.states
        return VStack(alignment: .leading, spacing: 12) {
            stepper
            heading(connectHeading)
            body("Sign in through each app. Silkwire never sees your password.")
            VStack(spacing: 10) { ForEach(pickedInOrder) { providerRow($0, state: states[$0] ?? .checking) } }
            if pickedInOrder.isEmpty { note("No one is picked yet. Go back to pick a teammate.") }
            if signInOff { note("Signing in and installing are turned off in this private test build. Nothing was checked or changed.") }
            note("Everyone ready joins your first room. Opening it sends nothing.")
            problemLine
        }
    }

    // MARK: Teammate names

    private var connectHeading: String { "Connect your teammates" }
    /// One field per teammate: OpenRouter's saved teammates by seat ID (read from Silkwire, not
    /// from the card's scan, so a reopened setup never shows them as one new teammate while it
    /// looks around), or one field for the teammate its sheet will make; otherwise the provider's single seat.
    private func nameKeys(_ provider: SetupProvider) -> [String] {
        let routers = store.preferences.openRouterSeats ?? []
        return provider == .openRouter && !routers.isEmpty ? routers.map(\.agent) : [provider.rawValue]
    }
    private var nameKeys: [String] { pickedInOrder.flatMap(nameKeys) }
    private static let newRouterKey = SetupProvider.openRouter.rawValue
    /// The field's text: what was typed, or the name Silkwire has now (the product's name before sign-in).
    private func shownName(_ key: String) -> String {
        (key == Self.newRouterKey ? newRouterName : teammateNames[key]) ?? SetupNames.current(key, store: store)
    }
    /// Each field's verdict under Settings' rules, the other cards' names included.
    private var nameVerdicts: [String: SetupNames.Verdict] {
        let keys = nameKeys
        func verdict(_ key: String, _ others: [String: String]) -> SetupNames.Verdict {
            // A field nobody touched keeps the name Silkwire gives anyway, and is never a problem.
            guard let typed = key == Self.newRouterKey ? newRouterName : teammateNames[key] else { return SetupNames.Verdict(name: SetupNames.current(key, store: store)) }
            return SetupNames.verdict(typed, agent: key, fallback: SetupNames.defaultName(key, store: store), others: others)
        }
        let own = Dictionary(keys.map { ($0, verdict($0, [:]).name) }) { first, _ in first }
        return Dictionary(keys.map { ($0, verdict($0, own)) }) { first, _ in first }
    }
    /// What the room preview, its caption and the cards call each teammate.
    private var nameLabels: [String: String] { nameVerdicts.mapValues(\.name) }
    private var namesBlocked: Bool {
        let verdicts = nameVerdicts
        return seats.contains { verdicts[$0.agent]?.problem != nil }
    }
    /// Typing is kept at once (with setup's progress), so Back, a cancelled sign-in, a retry or a
    /// relaunch all keep it.
    private func setTeammateName(_ key: String, _ value: String) {
        let text = String(value.prefix(200))
        if key == Self.newRouterKey { newRouterName = text } else { teammateNames[key] = text }
        let drafts = teammateNames, router = newRouterName
        setup.update { $0.teammateNames = drafts.isEmpty ? nil : drafts; $0.newOpenRouterName = router }
    }
    /// Gives each teammate who is on the list the name typed on its card, with Settings' rename,
    /// and then drops that draft: Silkwire's saved name is the truth from there on. A teammate
    /// not on the list yet keeps the draft. False if a name was refused or couldn't be saved; the
    /// typed name stays on its card.
    @discardableResult private func applyNames(only team: Set<String>? = nil) -> Bool {
        let verdicts = nameVerdicts
        var drafts = teammateNames, ok = true
        for key in teammateNames.keys.sorted() where team?.contains(key) ?? true {
            guard let verdict = verdicts[key], store.isTeammateAdded(key) else { continue }
            guard verdict.problem == nil else { ok = false; continue }
            if store.applySetupName(verdict.name, to: key) { drafts[key] = nil } else { ok = false }
        }
        if drafts != teammateNames {
            teammateNames = drafts
            setup.update { $0.teammateNames = drafts.isEmpty ? nil : drafts }
        }
        if !ok, !namesBlocked { problem = SetupNames.couldNotSave }
        return ok
    }
    /// OpenRouter's own sheet, its name field filled with the card's name.
    private func routerModel() -> OpenRouterSetupModel {
        let model = OpenRouterSetupModel(store: store)
        model.name = nameVerdicts[Self.newRouterKey]?.name ?? SetupNames.productName(Self.newRouterKey)
        return model
    }
    /// After the sheet: a saved teammate now has its own seat ID and the name it was saved with,
    /// so the card's draft for "the next one" is done. A cancel keeps it.
    private func routerSheetClosed() {
        guard (store.preferences.openRouterSeats?.count ?? 0) > routerSeatsBefore else { return }
        newRouterName = nil
        setup.update { $0.newOpenRouterName = nil }
    }
    private func nameField(_ key: String) -> some View {
        let verdict = nameVerdicts[key], fallback = SetupNames.defaultName(key, store: store)
        return VStack(alignment: .leading, spacing: 3) {
            Text(SetupNames.question).font(.system(size: 12.5, weight: .medium)).foregroundStyle(SetupColors.text2)
            TextField(fallback, text: Binding(get: { shownName(key) }, set: { setTeammateName(key, $0) }))
                .textFieldStyle(.plain).font(.system(size: 13.5))
                .padding(.horizontal, 10).padding(.vertical, 4).frame(maxWidth: 280)
                .background(SetupColors.window, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(verdict?.problem == nil ? SetupColors.line2 : SetupColors.warn))
                .accessibilityLabel(SetupNames.question)
                .accessibilityIdentifier("setup.teammateName." + key)
            Text(SetupNames.hint(fallback)).font(.system(size: 11.5)).italic().foregroundStyle(SetupColors.text3)
                .fixedSize(horizontal: false, vertical: true)
            if let problem = verdict?.problem {
                Text(problem).font(.system(size: 11.5)).foregroundStyle(SetupColors.warn).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func fold(_ key: String) -> Binding<Bool> {
        Binding(get: { folds.contains(key) }, set: { if $0 { folds.insert(key) } else { folds.remove(key) } })
    }
    /// One card per picked provider: its state in the provider layer's words, and one action.
    private func providerRow(_ provider: SetupProvider, state: ProviderSetupState) -> some View {
        let ready = state.isReady
        return HStack(alignment: .top, spacing: 12) {
            SetupLogo(teammate: TeammatePickerRules.card(provider), size: 36)
            // 6, not 8: with the name field, two cards still fit the fixed 640 pt setup window.
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(provider.familiarName).font(.system(size: 14, weight: .semibold))
                    Spacer(minLength: 8)
                    if ready { Text("✓ Ready").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(SetupColors.success) }
                }
                Text(ProviderRowCopy.line(provider, state)).font(.system(size: 12.5))
                    .foregroundStyle(ready ? SetupColors.success : SetupColors.text2).fixedSize(horizontal: false, vertical: true)
                ForEach(nameKeys(provider), id: \.self) { nameField($0) }
                SetupFoldOut(expanded: fold("provider." + provider.rawValue)) {
                    Text(ProviderRowCopy.details(provider))
                } trailing: { if !ready { providerAction(provider, state: state) } }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(ready ? SetupColors.cardSelected : SetupColors.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(ready ? SetupColors.success.opacity(0.6) : SetupColors.line, lineWidth: ready ? 1.5 : 1))
        .accessibilityElement(children: .contain).accessibilityLabel("\(provider.familiarName) account")
    }
    @ViewBuilder private func providerAction(_ provider: SetupProvider, state: ProviderSetupState) -> some View {
        switch state {
        case .checking:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Checking").font(.system(size: 12.5)).foregroundStyle(SetupColors.text2) }.frame(height: 30)
        case .connecting:
            HStack(spacing: 10) {
                Button("Cancel") { providers.cancel(provider) }.buttonStyle(SetupLinkButtonStyle()).font(.system(size: 12.5))
                Button {} label: { HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Connecting…") } }
                    .buttonStyle(SetupPrimaryButtonStyle(compact: true)).disabled(true)
            }
        case .waitingOnYou:
            HStack(spacing: 10) {
                Button("Cancel") { providers.cancel(provider) }.buttonStyle(SetupLinkButtonStyle()).font(.system(size: 12.5))
                Button("Resume sign-in") { providers.continueChoice(provider) }.buttonStyle(SetupPrimaryButtonStyle(compact: true))
            }
        case .ready:
            EmptyView()
        case .notFound, .found, .problem, .added, .setupNeeded, .reconnectNeeded:
            if !signInOff || provider == .openRouter {
                Button(SetupFlow.actionTitle(provider, state, appHere: appsHere.contains(provider))) { setUp(provider) }
                    .buttonStyle(SetupPrimaryButtonStyle(compact: true))
                    .disabled(states.values.contains { if case .connecting = $0 { return true }; if case .waitingOnYou = $0 { return true }; return false })
            }
        }
    }

    private var projectStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            stepper
            heading("Set up a project")
            body("Choose a location to create a project folder. Your teammates won't have access until you grant it.")
            VStack(alignment: .leading, spacing: 8) {
                Text("Projects folder").font(.system(size: 14, weight: .semibold))
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "folder.fill").foregroundStyle(SetupColors.folder)
                        .frame(width: 36, height: 36).background(SetupColors.folderSoft, in: RoundedRectangle(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 3) {
                        if let home = homeSelection {
                            Text(home.name).font(.system(size: 14, weight: .semibold))
                            Text(home.path).font(.system(size: 12.5)).foregroundStyle(SetupColors.text2).textSelection(.enabled)
                            if !home.available { Text("Unavailable at this path").font(.caption).foregroundStyle(SetupColors.warn) }
                        } else {
                            Text("Not chosen").font(.system(size: 14, weight: .semibold))
                            Text("Where your projects' folders go. Silkwire only saves the location.").font(.system(size: 12.5)).foregroundStyle(SetupColors.text2)
                        }
                    }
                    Spacer()
                    Button(homeSelection == nil ? "Choose…" : "Change…", action: chooseFolder).buttonStyle(SetupSecondaryButtonStyle(compact: true))
                }.padding(12).background(SetupColors.card, in: RoundedRectangle(cornerRadius: 12))
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Project name").font(.system(size: 14, weight: .semibold))
                TextField("Optional", text: $projectName)
                    .textFieldStyle(.plain).font(.system(size: 15))
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(SetupColors.card, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(SetupColors.line2))
                    .accessibilityLabel("Project name, optional")
                    .onChange(of: projectName) { _, value in if value.count > 80 { projectName = String(value.prefix(80)) } }
            }
            if showsDescription {
                VStack(alignment: .leading, spacing: 8) {
                    Text(SetupCopy.descriptionPrompt).font(.system(size: 14, weight: .semibold))
                    TextEditor(text: $purpose)
                        .font(.system(size: 14)).scrollContentBackground(.hidden)
                        .padding(8).frame(minHeight: 90, maxHeight: 130)
                        .background(SetupColors.card, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(SetupColors.line2))
                        .accessibilityLabel(SetupCopy.descriptionPrompt + " Optional")
                        .onChange(of: purpose) { _, value in if value.utf16.count > 2000 { purpose = SetupCopy.cleanPurpose(value) ?? "" } }
                    note("Optional. It becomes the Project Brief your teammates read. You can change it later.")
                }
            }
            note(showsDescription
                 ? "Your project gets its own folder inside the Projects folder, if you chose one. Nothing in it is shared until you allow it in Permissions."
                 : "Without a name, you start chatting without a project. You can make one any time.")
            problemLine
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .trailing, spacing: 7) {
            footerButtons
            if step == .connect, let reason = primaryReason {
                Text(reason).font(.system(size: 12.5)).foregroundStyle(SetupColors.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private var footerButtons: some View {
        HStack(spacing: 10) {
            Button("Exit setup", action: exitSetup).buttonStyle(SetupLinkButtonStyle(color: SetupColors.text2)).font(.system(size: 13))
                .keyboardShortcut("w", modifiers: .command)
                .accessibilityIdentifier("setup.exit")
            Spacer()
            if step != .connect, let reason = primaryReason {
                Text(reason).font(.system(size: 12.5)).foregroundStyle(SetupColors.text2).lineLimit(2).multilineTextAlignment(.trailing)
            }
            if step != .welcome { Button("Back", action: back).buttonStyle(SetupSecondaryButtonStyle()) }
            Button(action: primary) { HStack(spacing: 6) { Text(primaryTitle); Image(systemName: "arrow.right") } }
                .buttonStyle(SetupPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(primaryDisabled)
        }
    }
    private var secondaryTitles: [String] {
        step == .welcome ? [] : ["Back"]
    }
    private var primaryDisabled: Bool {
        switch step {
        case .welcome: return false
        case .name: return SetupCopy.cleanName(name).isEmpty
        case .team: return picks.isEmpty
        case .connect: return !plan.enabled || namesBlocked
        case .project: return seats.isEmpty
        }
    }
    /// Connection progress or the reason the next step is unavailable.
    private var primaryReason: String? {
        switch step {
        case .team: return picks.isEmpty ? "Pick a teammate to continue" : nil
        case .connect: return namesBlocked ? SetupNames.fixFirst : plan.reason
        // Step 5 starts only with someone ready (after a relaunch, until their account check lands).
        case .project: return seats.isEmpty ? "Go back to Connect to finish connecting a teammate." : nil
        default: return nil
        }
    }
    private var primaryTitle: String {
        switch step {
        case .welcome: return returning ? "Continue" : "Let's set up your room"
        case .name, .team: return "Continue"
        case .connect: return plan.title
        case .project: return "Start chatting"
        }
    }

    /// Moves to a step and saves it with every answer so far, so setup reopens there with its
    /// progress. Saves first and moves only if that worked; on failure it stays put and says so.
    @discardableResult private func go(_ next: SetupStep) -> Bool {
        let ids = pickedInOrder.map(\.rawValue)
        let cleanProject = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let ready = next == .project ? seats.map(\.agent) : nil
        if let ready {
            guard !ready.isEmpty, applyNames(only: Set(ready)) else { return false }
        } else if step == .connect { applyNames() }
        if next == .team || next == .connect { redetect() }
        guard setup.update({
            $0.resumeStep = next.key; $0.teammates = ids; $0.readyTeam = ready
            $0.projectName = cleanProject.isEmpty ? nil : cleanProject; $0.projectPurpose = SetupCopy.cleanPurpose(purpose)
        }) else { problem = Self.saveProblem; return false }
        problem = nil; exitUnsaved = false
        withAnimation(.easeOut(duration: 0.2)) { step = next }
        return true
    }

    private func primary() {
        switch step {
        case .welcome: go(.name)
        case .name:
            let clean = SetupCopy.cleanName(name)
            guard !clean.isEmpty else { return }
            do { try setup.setName(clean); setup.update { $0.draftName = nil }; go(.team) }
            catch { problem = "Couldn't save your name. Nothing else changed. Try again." }
        case .team:
            guard !picks.isEmpty else { return }
            // Account checks briefly put the current card in .connecting. Never
            // recompute the selection from that transient state, including after a restart.
            setPicks(picks, touched: true)
            go(.connect)
        case .connect:
            guard !primaryDisabled else { return }
            if go(.project) { source.cancelPending() }
        case .project:
            let seats = self.seats
            guard !seats.isEmpty, applyNames(only: Set(seats.map(\.agent))) else { return }
            finish(seats)
        }
    }
    /// Back keeps every answer: nothing typed or picked is cleared.
    private func back() {
        switch step {
        case .welcome: return
        case .name: go(.welcome)
        case .team: go(.name)
        case .connect: go(.team)
        case .project: go(.connect)
        }
    }
    /// Set up or Reconnect. OpenRouter's key sheet is a view, so this window presents it; every
    /// other provider runs the provider layer's own flow.
    private func setUp(_ provider: SetupProvider) {
        if provider == .openRouter { routerSeatsBefore = store.preferences.openRouterSeats?.count ?? 0; showingRouter = true }
        else if !signInOff { providers.connect(provider) }
    }
    static let saveProblem = "Couldn't save your progress, so setup stayed on this step. Try again, or choose Exit setup."
    /// Closes setup on purpose: it stays closed after a relaunch (the sidebar's "Finish setting up"
    /// and Help › Set Up Silkwire… bring it back). If that can't be saved, it stays open and says
    /// so; a second press closes anyway, so a broken disk can never trap the person here.
    private func exitSetup() {
        applyNames()
        let cleanProject = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = setup.update {
            $0.dismissed = true; $0.resumeStep = step.key; $0.teammates = pickedInOrder.map(\.rawValue)
            $0.projectName = cleanProject.isEmpty ? nil : cleanProject; $0.projectPurpose = SetupCopy.cleanPurpose(purpose)
        }
        guard saved || exitUnsaved else {
            exitUnsaved = true
            problem = Self.exitProblem
            return
        }
        source.cancelPending()
        store.status = saved ? "Setup closed. Finish setting up any time from the sidebar or Help › Set Up Silkwire…." : "Setup closed, but where you stopped couldn't be saved. Setup may open again next time."
        dismiss()
    }
    static let exitProblem = "Couldn't save where you are in setup. Choose Exit setup again to close anyway; setup may open again next time."

    private func chooseFolder() {
        let start = homeSelection.flatMap { $0.available ? $0.url : nil }
        guard let url = ProjectLocation.pick(title: "Choose a Projects folder",
                                              message: "Choose or make a folder for your projects. Silkwire saves the location only.",
                                              start: start, canCreate: true) else { return }
        useFolder(url)
    }
    /// Saves the Projects folder location only. No read grant: that stays in Permissions.
    private func useFolder(_ url: URL) {
        do {
            let home = try ProjectLocation.choose(url, environment: store.environment)
            if store.preferences.projectsHome != home { try store.setProjectsHome(home) }
            homeSelection = home; problem = nil
        } catch { problem = error.localizedDescription }
    }

    /// Opens the first room. Start chatting needs no Project, folder or grant; a project name
    /// on step 5 makes a Project first. Nothing is sent either way.
    private func finish(_ seats: [ProviderSeat]) {
        let chosen = seats.map(\.agent)
        let cleanProject = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        if step == .project, !cleanProject.isEmpty {
            if let failure = store.startFirstProject(name: cleanProject, brief: SetupCopy.cleanPurpose(purpose), home: homeSelection, seats: seats, recipients: chosen) {
                problem = failure; return
            }
        } else {
            guard store.startFirstChat(seats: seats, recipients: chosen) else {
                problem = "Couldn't open your room right now. Your answers are saved. Try again, or choose Exit setup."
                return
            }
        }
        if !setup.userName.isEmpty, setup.sharesIntroduction, let project = store.conversation.projectID { try? AgentBriefing.setShared(true, project: project) }
        if !setup.update({ $0.completed = true; $0.dismissed = false; $0.projectsHomeReadGrant = nil; $0.resumeStep = nil }) {
            store.status = "Your room is ready, but setup progress couldn't be saved, so the setup reminder may come back."
        }
        dismiss()
    }

    // MARK: Right pane: the room coming together

    /// Who the room preview draws: each picked provider, or its seats once they are on the list.
    private var shownTeam: [String] {
        if step == .project { return seats.map(\.agent) }
        return step.rawValue >= SetupStep.team.rawValue ? nameKeys : []
    }
    private var roomPane: some View {
        let shownTeam = self.shownTeam, labels = nameLabels
        // Step 5 draws the folder only once one is chosen.
        let folder = step == .project ? homeSelection?.url.lastPathComponent : nil
        return VStack(alignment: .leading, spacing: 14) {
            Text("YOUR ROOM").font(.system(size: 11, weight: .semibold)).tracking(0.9).foregroundStyle(SetupColors.text3)
            if step == .project, showsDescription {
                Text(projectName.trimmingCharacters(in: .whitespacesAndNewlines)).font(.system(size: 20, weight: .medium, design: .serif)).lineLimit(2)
            }
            Spacer(minLength: 0)
            SetupWeb(you: SetupCopy.cleanName(name).isEmpty ? "You" : SetupCopy.cleanName(name), photo: setup.photo, teammates: shownTeam,
                     connected: Set(seats.map(\.agent)), showsTeam: !shownTeam.isEmpty, folder: folder, showsFolder: folder != nil, labels: labels)
                .frame(width: 300, height: 320).frame(maxWidth: .infinity)
            if !shownTeam.isEmpty { SetupWebLegend().frame(maxWidth: .infinity).padding(.top, 10) }
            Spacer(minLength: 0)
            if !shownTeam.isEmpty || folder != nil {
                Text(SetupCopy.caption(teammates: shownTeam, folder: folder, labels: labels, connected: Set(seats.map(\.agent))))
                    .font(.system(size: 13)).foregroundStyle(SetupColors.text2).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(28)
    }
}

/// What a Connect card says. Tool names appear here, and only where they help.
enum ProviderRowCopy {
    static func line(_ provider: SetupProvider, _ state: ProviderSetupState) -> String {
        let name = provider.familiarName
        switch state {
        case .checking: return "Checking this Mac for \(name)."
        case .notFound: return provider == .openRouter ? "Add an OpenRouter API key to reach models from many companies." : "\(name) isn't set up on this Mac yet. Set up installs the official tool after you OK it, then you sign in."
        case .found(let note): return note ?? "Found on this Mac. Sign in with your \(name) account to finish."
        case .connecting(let text): return text
        case .waitingOnYou(let text): return text
        case .problem(let text): return text
        case .ready(let seats): return seats.count == 1 ? "\(seats[0].name) is ready to work with you." : SetupCopy.list(seats.map(\.name)) + " are ready to work with you."
        case .added(let seats): return "\(SetupCopy.list(seats.map(\.name))) \(seats.count == 1 ? "is" : "are") on your team. The account isn't confirmed yet."
        case .setupNeeded(let seats, let words): return "\(SetupCopy.list(seats.map(\.name))) \(seats.count == 1 ? "is" : "are") on your team. " + (words.isEmpty ? "Finish setting up to start." : words)
        case .reconnectNeeded(let seats): return "\(SetupCopy.list(seats.map(\.name))) worked here before and \(seats.count == 1 ? "is" : "are") signed out now. Reconnect to keep going."
        }
    }
    static func details(_ provider: SetupProvider) -> String {
        switch provider {
        case .claude: return "Claude works through Claude Code, Anthropic's official tool, with your Claude account. Whether your plan includes Claude Code is up to Anthropic. No API keys."
        case .chatGPT: return "ChatGPT works through Codex, OpenAI's official tool, with your ChatGPT account. Whether your plan includes Codex is up to OpenAI. No API keys."
        case .grok: return "Grok works through Grok Build, SpaceXSI's official tool, with your Grok account. Whether your plan includes Grok Build is up to SpaceXSI. No API keys."
        case .openRouter: return "OpenRouter reaches models from many companies with one API key, which Silkwire keeps in your Keychain. You pay OpenRouter for what you use."
        }
    }
}

/// Solid thread = connected (signed in), dashed = chosen, not connected yet. The samples are drawn
/// exactly like the picture's threads (`SetupWeb.thread`): green solid, teal dashed.
struct SetupWebLegend: View {
    var body: some View {
        HStack(spacing: 16) {
            item(dashed: false, "Ready")
            item(dashed: true, "Chosen, setup pending")
        }.font(.system(size: 11.5)).foregroundStyle(SetupColors.text2)
        .accessibilityElement(children: .combine)
    }
    private func item(dashed: Bool, _ label: String) -> some View {
        HStack(spacing: 6) {
            let thread = SetupWeb.thread(ready: !dashed)
            Path { p in p.move(to: CGPoint(x: 0, y: 1.5)); p.addLine(to: CGPoint(x: 24, y: 1.5)) }
                .stroke(thread.color, style: thread.style).frame(width: 24, height: 3)
            Text(label)
        }
    }
}

/// The little web: you in the middle, each picked teammate spread evenly around you, and
/// a folder below once one is chosen. No empty seats. A connected teammate's thread is solid green
/// with a green check; a chosen one who isn't connected yet has a dashed teal thread. A chosen
/// folder is joined the way a ready teammate is.
struct SetupWeb: View {
    let you: String
    var photo: NSImage? = nil
    let teammates: [String]
    var connected: Set<String> = []
    let showsTeam: Bool
    let folder: String?
    /// The folder node belongs to a project; setup draws it only on the project step.
    var showsFolder = true
    /// Names chosen on the Connect cards, by teammate ID, shown as they are typed.
    var labels: [String: String] = [:]
    var body: some View {
        GeometryReader { geo in
            let c = CGPoint(x: geo.size.width / 2, y: geo.size.height * 0.46)
            let shown = showsTeam ? teammates : []
            let seats = SetupWebLayout.seats(count: shown.count, center: c)
            let folderPoint = CGPoint(x: c.x, y: c.y + 140)
            ZStack {
                Self.silk(center: c).stroke(Self.strand, style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
                ForEach(Array(shown.enumerated()), id: \.element) { i, agent in
                    let on = connected.contains(agent)
                    let thread = Self.thread(ready: on)
                    Path { p in p.move(to: c); p.addLine(to: seats[i]) }.stroke(thread.color, style: thread.style)
                    node(agent, connected: on).position(seats[i])
                }
                if showsFolder {
                    let thread = Self.thread(ready: true)
                    Path { p in p.move(to: c); p.addLine(to: folderPoint) }.stroke(folder == nil ? SetupColors.line2 : thread.color, style: folder == nil ? StrokeStyle(lineWidth: 1.2, dash: [2, 4]) : thread.style)
                    ZStack {
                        Circle().fill(folder == nil ? SetupColors.card : SetupColors.folderSoft).frame(width: 40, height: 40)
                        Image(systemName: "folder").foregroundStyle(folder == nil ? SetupColors.text3 : SetupColors.folder)
                    }.position(folderPoint)
                    if let folder { Text(folder).font(.system(size: 11)).foregroundStyle(SetupColors.text2).position(x: folderPoint.x, y: folderPoint.y + 32) }
                }
                UserAvatar(name: you, photo: photo, size: 64).position(c)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SetupCopy.caption(teammates: showsTeam ? teammates : [], folder: folder, labels: labels, connected: connected))
    }
    /// The silk behind the seats: eight spokes and three rings of thread that sag a
    /// little toward the middle between spokes, slightly uneven so it reads as silk,
    /// not a radar or a chart. Replaces the old concentric circles (Jason, Nov 15).
    /// Light mode is a muted gray-purple: visible on the pale panel, and lighter
    /// than a dashed "Chosen, not connected yet" thread. Dark mode is the line
    /// this web already used.
    @ThemeColor(\.border, light: 0xB4AEC2) static var strand
    /// One look for each kind of thread, shared with the legend so the two can never differ.
    static func thread(ready: Bool) -> (color: Color, style: StrokeStyle) {
        ready ? (SetupColors.success, StrokeStyle(lineWidth: 2.2)) : (SetupColors.pending, StrokeStyle(lineWidth: 1.6, dash: [4, 4]))
    }
    static let silkRings: [CGFloat] = [44, 88, 132]
    static let silkSpokes = 8
    static let silkJitter: [CGFloat] = [1.0, 0.96, 1.03, 0.98, 1.02, 0.95, 1.01, 0.97]
    static func silk(center c: CGPoint) -> Path {
        Path { p in
            let n = silkSpokes
            func angle(_ i: Int) -> CGFloat { CGFloat(i) / CGFloat(n) * 2 * .pi - .pi / 2 }
            func point(_ i: Int, _ r: CGFloat) -> CGPoint {
                let a = angle(i), k = silkJitter[((i % n) + n) % n % silkJitter.count]
                return CGPoint(x: c.x + cos(a) * r * k, y: c.y + sin(a) * r * k)
            }
            let outer = (silkRings.last ?? 132) * 1.08
            for i in 0..<n { p.move(to: c); p.addLine(to: point(i, outer)) }
            for ring in silkRings {
                p.move(to: point(0, ring))
                for i in 0..<n {
                    let a = point(i, ring), b = point(i + 1, ring)
                    let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                    let sag = CGPoint(x: c.x + (mid.x - c.x) * 0.88, y: c.y + (mid.y - c.y) * 0.88)
                    p.addQuadCurve(to: b, control: sag)
                }
            }
        }
    }
    private func node(_ agent: String, connected on: Bool) -> some View {
        let teammate = SetupTeammate.cards.first { $0.id == agent } ?? SetupTeammate(id: agent, name: names[agent] ?? agent, maker: "")
        return VStack(spacing: 4) {
            SetupLogo(teammate: teammate, size: 52)
                .overlay(Circle().stroke(on ? SetupColors.success : Color.clear, lineWidth: 2))
                .overlay(alignment: .bottomTrailing) {
                    if on {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 16)).foregroundStyle(SetupColors.success)
                            .background(Circle().fill(SetupColors.panel).padding(1)).offset(x: 2, y: 2)
                    }
                }
            Text(labels[agent] ?? teammate.short).font(.system(size: 11, weight: .medium)).foregroundStyle(SetupColors.text2)
                .lineLimit(1).truncationMode(.tail).frame(maxWidth: 96)
                // A chosen name can be wider than the product's: the web's line passes behind it.
                .padding(.horizontal, 3).background(SetupColors.panel, in: RoundedRectangle(cornerRadius: 3))
        }.offset(y: 8)
    }
}

/// Sidebar reminder: "Finish setting up · N left". Only after setup was opened and left
/// unfinished, never before the first welcome, and not while setup is open.
struct SetupReminderCard: View {
    @ObservedObject var setup: SetupModel
    var body: some View {
        if setup.showsReminder {
            Button { setup.presented = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles").foregroundStyle(SilkwireTheme.accent)
                    Text("Finish setting up · \(setup.remaining) left").font(.sidebar(11.5, weight: .medium))
                    Spacer()
                }.padding(9).background(SilkwireTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Finish setting up, \(setup.remaining) left")
        }
    }
}

/// One consent screen per tool. Nothing is downloaded or run until Install. Two plain lines
/// up top; the address, what it writes, the shell profile note and the terms fold away under
/// "What gets installed?". Cancel and Install stay pinned and visible either way.
struct InstallConsentView: View {
    let plan: ConnectorInstallPlan
    let install: () -> Void
    let cancel: () -> Void
    @State private var details: Bool
    init(plan: ConnectorInstallPlan, install: @escaping () -> Void, cancel: @escaping () -> Void, expanded: Bool = false) {
        self.plan = plan; self.install = install; self.cancel = cancel; _details = State(initialValue: expanded)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                Text(ConnectorInstallCopy.consentTitle(plan)).font(.system(size: 22, weight: .medium, design: .serif))
                Text(ConnectorInstallCopy.consentSummary(plan)).font(.system(size: 13.5)).foregroundStyle(SetupColors.text2).fixedSize(horizontal: false, vertical: true)
                SetupFoldOut("What gets installed?", expanded: $details) {
                    ScrollView { detail.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8) }.frame(height: 300)
                }
            }.padding(24)
            Rectangle().fill(SetupColors.line).frame(height: 1)
            HStack(spacing: 10) {
                Spacer()
                Button("Cancel", action: cancel).buttonStyle(SetupSecondaryButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Install", action: install).buttonStyle(SetupPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }.padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(width: 520).foregroundStyle(SetupColors.text).background(SetupColors.window)
    }
    private var detail: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ConnectorInstallCopy.consentIntro(plan)).font(.system(size: 12.5)).foregroundStyle(SetupColors.text2).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow { label("From"); Text(plan.company) }
                GridRow { label("Downloads"); VStack(alignment: .leading, spacing: 3) { Text(plan.url.absoluteString).font(.system(size: 12.5, design: .monospaced)).textSelection(.enabled); Text("It may forward to \(plan.company)'s download server (\(plan.hosts.subtracting([plan.url.host ?? ""]).sorted().joined(separator: ", "))). Any other address is refused.").font(.system(size: 11.5)).foregroundStyle(SetupColors.text3).fixedSize(horizontal: false, vertical: true) } }
                GridRow { label("Writes"); VStack(alignment: .leading, spacing: 3) { ForEach(plan.writes, id: \.self) { Text($0).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true) } } }
                GridRow { label("Shell profile"); Text(plan.shellProfile).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true) }
            }.font(.system(size: 12.5)).foregroundStyle(SetupColors.text)
            Text(ConnectorInstallCopy.noAdmin(plan) + " " + plan.terms).font(.system(size: 12)).foregroundStyle(SetupColors.text3).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func label(_ text: String) -> some View { Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(SetupColors.text3).frame(width: 92, alignment: .leading) }
}

private struct SetupDefaultAction: ViewModifier {
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.keyboardShortcut(.defaultAction) }
        else { content }
    }
}
