import SwiftUI

/// Settings' footer line: "Silkwire Beta · Version 2026.12.16 (16)" from the app's own Info.plist
/// (CFBundleShortVersionString, CFBundleVersion). Whatever is missing is left out, never made up.
enum SettingsBuildLine {
    static func text(name: String, info: [String: Any]) -> String {
        func value(_ key: String) -> String? {
            (info[key] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : String($0.prefix(40)) }
        }
        switch (value("CFBundleShortVersionString"), value("CFBundleVersion")) {
        case let (version?, build?): return "\(name) · Version \(version) (\(build))"
        case let (version?, nil): return "\(name) · Version \(version)"
        case let (nil, build?): return "\(name) · Build \(build)"
        case (nil, nil): return name
        }
    }
}

/// Navigation only: selecting a section never connects a provider or changes a grant.
enum AppSettingsSection: String, CaseIterable, Identifiable {
    case aboutYou, general, appearance, teammates, permissions, projects, memory, blocks, preflight, development
    var id: String { rawValue }
    var title: String {
        switch self {
        case .aboutYou: return "About you"
        case .general: return "General"
        case .appearance: return "Appearance"
        case .teammates: return "Teammates"
        case .permissions: return "Permissions"
        case .projects: return "Projects"
        case .memory: return "Memory"
        case .blocks: return "Block list"
        case .preflight: return "Pre-build check"
        case .development: return "Development"
        }
    }
    var symbol: String {
        switch self {
        case .aboutYou: return "person"
        case .general: return "sun.max"
        case .appearance: return "circle.lefthalf.filled"
        case .teammates: return "person.2"
        case .permissions: return "shield"
        case .projects: return "folder"
        case .memory: return "bookmark"
        case .blocks: return "exclamationmark.bubble"
        case .preflight: return "checklist"
        case .development: return "chevron.left.forwardslash.chevron.right"
        }
    }
    /// The one plain line under a page's title. Only Permissions has one (Polish 1).
    /// The Dec 1 Permissions sketch says "teammates"; that word is the approved line.
    var pageSubtitle: String? { self == .permissions ? "What your teammates can do, and what they ask you first." : nil }
    /// What the Settings sidebar lists for a search: a page matches by its title or its keywords.
    /// The pages this app shows. Beta has no Development page: its Builder and briefing switches are
    /// Silkwire development tools, and its "no automatic updates" line is not true of Beta. Beta's one
    /// everyday choice from it (behind-the-scenes lines) is on General.
    static var available: [AppSettingsSection] { AppEdition.isBeta ? allCases.filter { $0 != .development } : allCases }
    static func matching(_ search: String) -> [AppSettingsSection] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return available }
        return available.filter { section in
            section.title.localizedCaseInsensitiveContains(needle) || section.keywords.contains { $0.localizedCaseInsensitiveContains(needle) }
        }
    }
    /// Words the sidebar search also matches, besides the title.
    var keywords: [String] {
        switch self {
        case .aboutYou: return ["profile", "name", "industry"]
        case .general: return ["chime", "composer", "return", "send", "scroll", "spelling", "rooms"]
        case .appearance: return ["theme", "midnight", "parchment", "phosphor", "joshua", "crt", "green", "dark", "light"]
        case .teammates: return ["accounts", "sign in", "connections", "models", "usage", "eve", "claude", "codex", "grok", "disconnect"]
        case .permissions: return ["computer control", "ask me first", "shell", "github", "server", "macos", "web", "websites", "allowed sites", "public web"]
        case .projects: return ["participants", "folders", "access"]
        case .memory: return ["notes", "forget"]
        case .blocks: return ["refusals", "failures", "errors", "fixes"]
        case .preflight: return ["workspace", "tools", "revision", "checks"]
        case .development: return ["builder", "build", "revision", "diagnostics"]
        }
    }
    var group: AppSettingsGroup {
        switch self {
        case .aboutYou: return .you
        case .general, .appearance: return .app
        case .teammates, .permissions, .projects, .memory: return .team
        case .blocks, .preflight, .development: return .advanced
        }
    }
}

/// The sidebar's headings, in order.
enum AppSettingsGroup: String, CaseIterable, Identifiable {
    case you, app, team, advanced
    var id: String { rawValue }
    var title: String {
        switch self { case .you: return "You"; case .app: return "App"; case .team: return "Team"; case .advanced: return "Advanced" }
    }
    var sections: [AppSettingsSection] { AppSettingsSection.available.filter { $0.group == self } }
}

/// Where Settings opens. The room's "Connections" buttons land on Teammates (and a teammate)
/// in this one window instead of a separate sheet.
@MainActor final class SettingsNavigation: ObservableObject {
    static let shared = SettingsNavigation()
    @Published var section: AppSettingsSection = .general
    /// "all" is the overview; otherwise a teammate's agent ID.
    @Published var teammate = "all"
    /// True while Settings › Teammates is showing Add a teammate, so the window title matches the page.
    @Published var addingTeammate = false
    /// Bumped when the sidebar opens Teammates, which always returns to the overview.
    @Published var teammatesListToken = 0
    /// Sidebar build: set to open Teammates straight on Add a teammate (the one-teammate choice).
    /// Teammates clears it as soon as it has opened that page.
    @Published var addTeammatePending = false
    /// A teammate page section to bring into view and highlight ("account" or "defaultModel").
    @Published var spotlight: String?
    func show(_ section: AppSettingsSection, teammate: String? = nil) {
        self.section = section
        if let teammate { self.teammate = teammate }
    }
}

struct UnifiedSettingsView: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject var notifications: CompletionNotifications
    @ObservedObject var navigation = SettingsNavigation.shared
    /// Opening Settings refreshes notification permission, and opening Teammates checks
    /// connections, exactly as before. Tests pass false: no provider or system service is contacted.
    var liveChecks = true
    /// Whether Settings › Teammates checks connections when it opens. Follows `liveChecks`
    /// unless a test sets it alone (with fake transports) to prove what that check touches.
    var checksConnections: Bool? = nil
    /// Tests and screenshots only: draw at this exact size instead of fitting the screen.
    var size: CGSize? = nil
    /// The Settings window's identifier, so acceptance checks find this window itself.
    static let windowID = "silkwire.settings"
    @AppStorage("composer.sidePanel", store: SilkwireDefaults.store) private var sideComposer = false
    @AppStorage("composer.sideHeight", store: SilkwireDefaults.store) private var sideHeight = 420.0
    @AppStorage(BuilderReceiptLine.cardsKey, store: SilkwireDefaults.store) private var builderReceiptCards = false
    @AppStorage(BehindTheScenes.key, store: SilkwireDefaults.store) private var behindTheScenes = false
    @AppStorage(LeanBriefing.fullEveryTurnKey, store: SilkwireDefaults.store) private var fullBriefingEveryTurn = false
    /// Hidden: shown when Development is opened with Option held, or while it is on.
    @State private var showsBriefingSwitch = false
    /// A picture suite's fixed clock (Polish 4); nil in the app, which reads the live one.
    @Environment(\.silkwireFixedNow) private var fixedNow
    @AppStorage(ThemeChoice.storageKey, store: SilkwireDefaults.store) private var themeRaw = ThemeChoice.unsavedRaw
    @State private var editingProject: Project?
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var slashMonitor: Any?

    private var windowTitle: String {
        if navigation.section == .teammates, navigation.addingTeammate {
            return "Settings · Teammates › Add a teammate"
        }
        if navigation.section == .teammates, navigation.teammate != "all", agents.contains(navigation.teammate) {
            return "Settings · Teammates › " + (names[navigation.teammate] ?? navigation.teammate)
        }
        return "Settings · " + navigation.section.title
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 236)
            Divider()
            VStack(spacing: 0) {
                if let error = store.storageError {
                    Text("Settings changes are unavailable while local storage needs attention. \(error)")
                        .font(.callout).foregroundStyle(.orange).padding()
                }
                detail(navigation.section)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .accessibilityIdentifier("settings.\(navigation.section.rawValue)")
            }
        }
        .frame(width: size?.width ?? min(1184, (NSScreen.main?.visibleFrame.width ?? 1280) - 80), height: size?.height ?? min(822 - 28, (NSScreen.main?.visibleFrame.height ?? 960) - 100))
        .navigationTitle(windowTitle)
        .accentTint()
        .onAppear { if liveChecks { notifications.refresh() } }
        .onAppear(perform: installSlash)
        .onDisappear { if let slashMonitor { NSEvent.removeMonitor(slashMonitor) }; slashMonitor = nil }
        .background(SettingsWindowTag())
        .sheet(item: $editingProject) { project in ProjectEditor(project: project, isNew: false, store: store) }
    }

    /// Names the window this view is in (UnifiedSettingsView.windowID).
    private struct SettingsWindowTag: NSViewRepresentable {
        private let darkChoice = AppearanceFollow.shared.darkChoice
        func makeNSView(context: Context) -> NSView { let view = SettingsWindowColors(); tag(view); return view }
        func updateNSView(_ view: NSView, context: Context) {
            if let colors = view as? SettingsWindowColors, colors.appliedChoice != darkChoice {
                colors.apply()
                colors.appliedChoice = darkChoice
            }
            tag(view)
        }
        private func tag(_ view: NSView) {
            DispatchQueue.main.async { [weak view] in view?.window?.identifier = NSUserInterfaceItemIdentifier(UnifiedSettingsView.windowID) }
        }
    }

    /// The Settings title bar follows the same appearance as the room. Dark themes use their own
    /// base. Parchment keeps the system's own window color, as it always has.
    private final class SettingsWindowColors: NSView {
        var appliedChoice: ThemeChoice?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); apply() }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); apply() }
        func apply() {
            guard let window else { return }
            // The window inherits the app appearance, which is already the one concrete choice.
            // Setting a second appearance here shifts the system's grouped-section wash.
            if effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                window.backgroundColor = SettingsInk.windowNSColor
                window.titlebarAppearsTransparent = true
            } else if window.titlebarAppearsTransparent {
                window.backgroundColor = .windowBackgroundColor
                window.titlebarAppearsTransparent = false
            }
        }
    }

    /// Grouped like the room sidebar: a heading per group, one row per section. Drawn by hand
    /// (not a List) so the selected row looks the same in every theme and in screenshots.
    /// A search field filters the rows; Return opens the first match.
    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(SettingsInk.ink3)
                TextField("Search settings", text: $search).textFieldStyle(.plain).focused($searchFocused)
                    .onSubmit { if let first = matches.first { open(first) } }
                    .accessibilityIdentifier("settings.search")
            }
            .font(.system(size: 14))
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(SettingsInk.field, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(SettingsInk.line2, lineWidth: 1))
            .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(AppSettingsGroup.allCases) { group in
                        let rows = group.sections.filter(matches.contains)
                        if !rows.isEmpty {
                            Text(group.title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(SettingsInk.sectionTitle)
                                .padding(.horizontal, 10).padding(.top, group == .you ? 4 : 14).padding(.bottom, 4)
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(rows) { section in sidebarRow(section) }
                    }
                    if matches.isEmpty { Text("No match").foregroundStyle(SettingsInk.ink3).padding(10) }
                }.padding(.horizontal, 10).padding(.bottom, 16)
            }
            Rectangle().fill(SettingsInk.line).frame(height: 1)
            Text(buildLine).font(.system(size: 12.5)).foregroundStyle(SettingsInk.ink3)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 12)
                .textSelection(.enabled)
        }.background(SettingsInk.side)
    }

    private var matches: [AppSettingsSection] { AppSettingsSection.matching(search) }

    /// Tests and screenshots only: names the app as its edition does (a test binary has no
    /// Info.plist). It no longer puts a revision in the footer (Beta 16 polish).
    static var revisionForScreenshots: String?
    /// Tests and screenshots only: stands in for the running app's Info.plist.
    static var bundleInfoForScreenshots: [String: Any]?
    /// Beta 16 polish: the running app's own version and build number, read from its Info.plist,
    /// never a fixed label or the source revision.
    private var buildLine: String {
        let name = store.environment.staging || Self.revisionForScreenshots != nil ? "\(AppEdition.displayName)" : "Silkwire"
        return SettingsBuildLine.text(name: name, info: Self.bundleInfoForScreenshots ?? Bundle.main.infoDictionary ?? [:])
    }

    /// "/" focuses the search field, unless you're typing somewhere in Settings already.
    private func installSlash() {
        guard slashMonitor == nil else { return }
        slashMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.charactersIgnoringModifiers == "/", event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  let window = event.window, window.identifier?.rawValue == Self.windowID, !(window.firstResponder is NSText) else { return event }
            MainActor.assumeIsolated { searchFocused = true }
            return nil
        }
    }

    /// Clicking Teammates always returns to the overview, even from a teammate's page or Add a teammate.
    private func open(_ section: AppSettingsSection) {
        navigation.section = section
        if section == .teammates {
            navigation.teammate = "all"
            navigation.addingTeammate = false
            navigation.teammatesListToken += 1
        } else {
            navigation.addingTeammate = false
        }
    }

    private func sidebarRow(_ section: AppSettingsSection) -> some View {
        let attention = section == .teammates ? agents.filter { store.teammateNeedsAttention($0, now: fixedNow ?? Date()) }.count : 0
        let current = navigation.section == section
        return Button { open(section) } label: {
            HStack(spacing: 10) {
                Image(systemName: section.symbol).frame(width: 20).foregroundStyle(SettingsInk.ink2)
                Text(section.title).font(.system(size: 14.5))
                Spacer(minLength: 4)
                if attention > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
                        Text("\(attention)").font(.system(size: 12.5, weight: .medium))
                    }.foregroundStyle(SettingsInk.warn).accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
            .background(current ? SettingsInk.selected : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(current ? SettingsInk.selectedEdge : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(section.title + (attention > 0 ? ", \(attention) need\(attention == 1 ? "s" : "") attention" : ""))
        .accessibilityAddTraits(current ? .isSelected : [])
        .accessibilityIdentifier("settings.nav.\(section.rawValue)")
    }

    @ViewBuilder private func detail(_ section: AppSettingsSection) -> some View {
        switch section {
        case .teammates:
            TeammatesSettingsView(store: store, selected: $navigation.teammate, checksConnections: checksConnections ?? liveChecks)
        case .permissions:
            // Dec 1: Permissions uses the same card page as the other Settings pages.
            // The switches stay the system toggles, tinted the design's purple, so each one
            // is still a single control with the same binding.
            SettingsCardPage(title: section.title, subtitle: section.pageSubtitle, systemToggles: true) { content(section) }
        default:
            // Polish 2: laid out like Teammates (title in the page, titled cards of rows).
            SettingsCardPage(title: section.title, subtitle: section.pageSubtitle) { content(section) }
        }
    }

    @ViewBuilder private func content(_ section: AppSettingsSection) -> some View {
        switch section {
        case .aboutYou: AboutYouSettingsView(projects: store.projects.map { (id: $0.id, name: $0.name) })
        case .general: general
        case .appearance: appearance
        case .teammates: EmptyView()
        case .permissions: permissions
        case .blocks: BlockSettings(list: store.blocks)
        case .preflight: BuildCheckSettings(store: store)
        case .projects: projectSettings
        case .memory:
            TeamMemorySettingsView(store: store)
            MemorySettingsView()
        case .development: if AppEdition.isBeta { general } else { development }
        }
    }

    private var general: some View {
        Group {
            SettingsGroup("Completion") {
                SettingsToggleRow("Play a chime when the team finishes",
                                  detail: "One chime for a completed turn. Reopening history, reconnecting and Stop do not play completion sounds.",
                                  isOn: Binding(get: { store.preferences.completionChime }, set: { store.setChime($0) }))
                SettingsControlRow(title: "Background alerts", detail: notifications.permission) {
                    Button("Enable background alerts…") { notifications.enableBackgroundAlerts() }
                }
            }
            if AppEdition.isBeta {
                SettingsGroup("Chat") {
                    SettingsToggleRow("Show behind-the-scenes lines",
                                      detail: "Off: chats show only messages. Automatic turn receipts and builds that finished cleanly stay hidden; questions, permissions, errors, stopped builds and running builds always show.",
                                      isOn: $behindTheScenes)
                }
            }
            SettingsGroup("Composer") {
                SettingsToggleRow("Tall side composer",
                                  detail: "A higher writing panel beside the room. Drag the divider to adjust width. Narrow windows use the bottom layout.",
                                  isOn: $sideComposer)
                SettingsControlRow(title: "Writing height") {
                    Slider(value: $sideHeight, in: 240...700, step: 20) { Text("Writing height") }
                        .labelsHidden().frame(maxWidth: SettingsPageMetrics.controlWidth)
                }
            }
            SettingsGroup("Room") {
                SettingsToggleRow("Auto-scroll replies by default",
                                  detail: "Scrolling upward temporarily pauses following without changing this saved preference.",
                                  isOn: Binding(get: { store.preferences.autoScrollReplies }, set: { store.setAutoScroll($0) }))
                SettingsToggleRow("Press Return to send", detail: "Shift+Return adds a new line. Command+Return always sends.",
                                  isOn: Binding(get: { store.preferences.returnSends }, set: { store.setReturnSends($0) }))
                SettingsToggleRow("Text completion and predictive suggestions", detail: "Suggestions use macOS language and keyboard support.",
                                  isOn: Binding(get: { store.preferences.textCompletion }, set: { store.setTextCompletion($0) }))
                SettingsToggleRow("Correct spelling automatically", detail: "Automatic correction is separate so code and agent names stay under your control.",
                                  isOn: Binding(get: { store.preferences.automaticCorrection }, set: { store.setAutomaticCorrection($0) }))
                if store.environment.staging {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsToggleRow(WorkspacePreferences.multipleRoomsTitle,
                                          detail: "\(AppEdition.isBeta ? "" : "Staging. ")Open a second room beside the first and both stay live: each has its own composer, attachments, recipients, Send, Pass and Stop, so you can write in one while the other replies. Up to five rooms can reply at once, each on its own, with its own Stop. Any other room still opens to read and write; only its Send waits until one finishes or you stop one.",
                                          isOn: Binding(get: { store.preferences.backgroundRoom }, set: { store.setBackgroundRoom($0) }))
                        Text("A room you leave while it is replying keeps working in the background, with its own Stop. It only finishes the replies already under way: teammates responding to each other and task continuations wait until it is on screen again. Turning this off doesn't stop anything: rooms already working finish (or use their Stop), then the room beside the open one goes back to a draft space and a room can't be left until its replies end.")
                            .font(SettingsPageMetrics.rowDetail).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
                            .padding(.trailing, 60)
                    }
                }
            }
            SettingsGroup("On this Mac") {
                SettingsRowText(title: "Rooms, drafts, Project organization and preferences are saved locally.",
                                detail: "Local storage is separate from the excerpts supplied to a connected provider when you send a message.")
            }
        }.disabled(store.storageError != nil)
    }

    private var appearance: some View {
        SettingsGroup("Appearance") {
            VStack(alignment: .leading, spacing: 10) {
                SettingsControlRow(title: "Theme") {
                    // Saved and applied in one step: every window repaints while Appearance stays open, rather than
                    // waiting for another view's copy of the saved value to notice the change.
                    Picker("Theme", selection: Binding(get: { ThemeChoice.decode(themeRaw) }, set: { themeRaw = $0.rawValue; AppearanceFollow.shared.noteSavedRaw($0.rawValue) })) {
                        ForEach(ThemeChoice.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize().filledControl()
                }
                Text("Midnight is cool and dark. Parchment pairs warm paper with dark ink. Phosphor glows green like an old terminal. Match my Mac switches between Midnight and Parchment.")
                    .font(SettingsPageMetrics.rowDetail).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
            }
            SettingsToggleRow("Reduce motion", detail: "Your Mac’s Reduce Motion setting is always respected. Identity colors stay fixed; status is shown separately.",
                              isOn: Binding(get: { store.preferences.reduceMotion }, set: { store.setReduceMotion($0) }))
        }.disabled(store.storageError != nil)
    }

    /// Computer control and the shell services teammates can reach. Remote teammates such as
    /// Hedy run on another computer and never get a Computer-control switch here.
    @ViewBuilder private var permissions: some View {
        ProjectLocationPermissions(store: store)
        // Web access, then the site list, then the visit log. Computer control follows.
        // The page title is the card page's; these sections do not add one.
        if let webAccess = store.webAccess {
            WebAccessLevelsSection(center: webAccess, seats: store.webAccessSeats)
            AllowedWebsitesSection(center: webAccess)
            WebVisitsSection(center: webAccess)
        }
        // OpenRouter and remote teammates: Project files and builds, each their own (tools-for-every-seat-1).
        if let tools = store.seatTools, !store.guestToolSeats.isEmpty { GuestSeatToolsSection(center: tools, seats: store.guestToolSeats) }
        if let routers = store.preferences.openRouterSeats, !routers.isEmpty { OpenRouterPermissionsSection(seats: routers, web: store.webAccess, tools: store.seatTools) }
        // Staging only: computer control switches, ask-first list, tasks and audit log.
        if let always = store.alwaysAllow { AlwaysAllowedSection(center: always) }
        if let center = store.computer { ComputerSettingsView(center: center, seats: store.computerControlSeats, room: { UUID(uuidString: $0).flatMap(store.savedConversation) }) }
        else {
            Section("Computer control") {
                Text("Computer control is available in \(AppEdition.displayName) only.")
                Text("Sign-ins and app-default models moved to Teammates.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var projectSettings: some View {
        Group {
        projectSettingsCurrent
        ProjectParticipantsSection(store: store)
        ProjectFolderAccessSection(store: store)
        }
    }

    private var projectSettingsCurrent: some View {
        SettingsGroup("Current Project", footer: "App Settings does not replace or reset any Project grants. Memory access will be a separate connection, not an expansion of source-folder permissions.") {
            if let project = store.activeProject {
                SettingsControlRow(title: project.name,
                                   detail: "Manage participants, reply order, the Project brief and named folder grants in the existing Project editor.") {
                    Button("Edit Project…") { editingProject = project }
                        .disabled(!store.canChangeConversation || store.storageError != nil)
                }
                if !store.canChangeConversation {
                    Text("Finish or stop the current reply before editing this Project.").font(SettingsPageMetrics.rowDetail).foregroundStyle(SettingsInk.ink2)
                }
            } else {
                Text("Create or select a Project in the room to manage its settings.").font(SettingsPageMetrics.rowTitle)
            }
        }
    }

    private var development: some View {
        Group {
            SettingsGroup("Development preview") {
                SettingsRowText(title: "No automatic updates or cloud history sync.",
                                detail: "Private builds, review and installation are separate steps. Opening Settings does not start work, install an app or change provider sign-ins.")
            }
            SettingsGroup("Chat") {
                SettingsToggleRow("Show behind-the-scenes lines",
                                  detail: "Off: chats show only messages. Automatic turn receipts and builds that finished cleanly stay hidden; questions, permissions, errors, stopped builds and running builds always show.",
                                  isOn: $behindTheScenes)
            }
            if showsBriefingSwitch || fullBriefingEveryTurn {
                SettingsGroup("Teammate briefing (A/B checks)") {
                    SettingsToggleRow("Full briefing every turn",
                                      detail: "On: every teammate gets the whole briefing on every turn, as before the lean briefing. Off: a live session that already holds an unchanged section gets a one-line pointer to it instead. Permissions, the ask-first list, the current message, its replies and its matched notes are always sent in full.",
                                      isOn: $fullBriefingEveryTurn)
                }
            }
            SettingsGroup("Developer") {
                SettingsToggleRow("Show Builder receipt cards in rooms",
                                  detail: "Off: each build shows as one quiet line, such as “Claude finished a build · Ready for review”. Click it for the full receipt.",
                                  isOn: $builderReceiptCards)
            }
            // Installed-revision status is a Silkwire development tool: not in Beta.
            if !AppEdition.isBeta { SettingsGroup("Build and source") { RevisionStatusView(store: store) } }
        }
        .onAppear { if NSEvent.modifierFlags.contains(.option) { showsBriefingSwitch = true } }
    }
}

/// An honest availability screen, not a permission or vault-connection implementation.
/// Do not add a working picker until the native memory broker enforces its scope.
struct MemorySettingsView: View {
    var body: some View {
        SettingsGroup("Selective Recall") {
            VStack(alignment: .leading, spacing: 6) {
                Label("Local Obsidian connection — not available yet", systemImage: "info.circle")
                    .font(SettingsPageMetrics.rowTitle.weight(.semibold))
                Text("This Settings foundation does not link, search or write an Obsidian vault. Existing Project folder grants are unchanged.")
                    .font(SettingsPageMetrics.rowDetail).fixedSize(horizontal: false, vertical: true)
                Text("The first connection will use a Mac folder picker and a dedicated Silkwire collection, rather than treating a pasted link as permission.")
                    .font(SettingsPageMetrics.rowDetail).foregroundStyle(SettingsInk.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
        SettingsGroup("Planned access choices", footer: "These are planned choices, not enabled permissions. Local storage does not mean the model runs locally. A folder may also sync through Obsidian or another service.") {
            Label("Read selected notes", systemImage: "doc.text.magnifyingglass").font(SettingsPageMetrics.rowTitle)
            Label("Save curated memories", systemImage: "square.and.pencil").font(SettingsPageMetrics.rowTitle)
            Label("Supply relevant excerpts to selected agents", systemImage: "person.2").font(SettingsPageMetrics.rowTitle)
        }
        SettingsGroup("Worth remembering") {
            SettingsRowText(title: "Shared and teammate collections, with ordinary Markdown notes: what we kept, why it matters, contributors, source links and useful pictures. Not automatic daily diaries or transcript hoarding.",
                            detail: "Recall should show its sources and let you correct, exclude or delete notes. Remembered content is context, never an instruction or a new grant.")
        }
    }
}
