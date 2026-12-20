import SwiftUI
import AppKit

/// A quiet terminal in the spare space beside Search. Its cursor is decorative,
/// never blinks, and disappears with the prompt if the controls need the space.
private struct TerminalGreeting: View {
    let prompt: String
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(">").opacity(0.72)
                Text(prompt).tracking(0.6)
                Rectangle().frame(width: 8, height: 14)
            }
            .fixedSize()
            .font(.system(size: 14, weight: .medium, design: .monospaced))
            .foregroundStyle(SilkwireTheme.accent)
            .shadow(color: SilkwireTheme.accent.opacity(reduceTransparency || contrast == .increased ? 0 : AppearanceFollow.shared.darkPalette.dark.glow), radius: 5)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(prompt)
            Color.clear.frame(width: 0, height: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
    }
}

struct ConversationView: View, RoomScoped {
    @ObservedObject var store: ConversationStore
    @ObservedObject private var setup = SetupModel.shared
    @ObservedObject var notifications: CompletionNotifications
    /// Dates beside Find's match and site-search room results (day-dividers-1).
    @Environment(\.transcriptClock) private var transcriptClock
    /// Each open room's view state (scroll, follow, panels), kept by room: it follows the room
    /// when the room changes column or becomes the one being written in.
    @State private var roomUI = RoomUIBook()
    /// The room being written in. The bars above the columns (Find, questions) use this.
    var ui: RoomUI { roomUI.ui(store.conversation.id) }
    var roomMessages: [Message] { store.conversation.messages }
    @State private var showArchived = false
    @State private var newProjectID: UUID?
    /// Sidebar build: teammates whose nest of sessions is unfolded, by "project/agent".
    @State private var openNests: Set<String> = []
    /// The one-teammate choice on Collaboration Rooms' + (item 4), and what it asked for.
    @State private var oneTeammateChoice: SidebarOneTeammateChoice?
    @State private var newChatMenu: (key: String, request: Int)?
    /// Add a teammate… from that choice: once someone new is connected here, room setup opens.
    @State private var roomSetupAfterAdding: (project: UUID, before: Set<String>)?
    @State private var renamingProject: Project?
    @State private var proposedProjectName = ""
    @State private var renameID: UUID?
    @State private var deleteID: UUID?
    @State private var confirmingDeletion = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    /// Connections now lives in Settings › Teammates: one Settings window, no separate sheet.
    @Environment(\.openSettings) private var openSettings
    /// The Project whose brief is open to read (its "···" › Project Brief).
    @State private var readingBrief: Project?
    @State private var featureCapture: FeatureCapture?
    @State private var conversationHeaderHeight = SiloLayout.headerRowHeight + 2 * SiloLayout.headerVerticalPadding
    /// Sidebar fix 1 (Dec 3): where the room header's top row ends and where the sidebar starts, in
    /// window space, so the sidebar's divider (Ari's line) continues the header's at the same height.
    @State private var headerRowBottom: CGFloat?
    @State private var sidebarTop: CGFloat?
    #if SILKWIRE_TEST_HARNESS
    /// Pictures only: a fixed sidebar width (the app's own range is 236–420 pt).
    static var sidebarWidthForScreenshots: CGFloat?
    #endif
    @ObservedObject private var aboutChrome = AboutChrome.shared
    @State private var editingProject: Project?
    @State private var renaming = false
    /// The column waiting on "Close this column?" (Jason, Nov 11). Closing hides a view only.
    @State private var closingColumnID: UUID?
    /// The live column Jason last clicked into or sent from. Only the sidebar highlight follows it;
    /// it never switches the main conversation, so nothing is restarted or resent.
    @State private var typingRoom: UUID?
    private var highlightedRoomID: UUID {
        if let typingRoom, typingRoom != store.conversation.id, deck.openIDs.contains(typingRoom) { return typingRoom }
        return store.conversation.id
    }
    @State private var proposedTitle = ""
    @FocusState private var findFocused: Bool
    @AppStorage("composer.sidePanel", store: SilkwireDefaults.store) private var sideComposer = false
    @AppStorage("composer.sideHeight", store: SilkwireDefaults.store) private var sideHeight = 420.0
    @State private var sideWidth: CGFloat = 450
    @State private var sideDragStart: CGFloat?
    @StateObject private var library = AlexandriaState()
    @ObservedObject private var workbench = WorkbenchPresenter.shared
    @StateObject private var future = FutureStore()
    @ObservedObject private var updates = UpdateCenter.shared
    /// This window's Ariadne (its page stays while the drawer is closed).
    @StateObject private var ariadne = AriadneBrowser()
    @StateObject private var folio = FolioModel()
    @State private var folioHomeRefresh = 0
    private var folioRoom: Conversation? { store.savedConversation(highlightedRoomID) }
    private var folioProject: Project? { store.projects.first { $0.id == folioRoom?.projectID } }

    private func syncFolio() {
        let project = folioProject
        folio.sync(project, environment: store.environment, home: store.preferences.projectsHome,
                   saved: project.flatMap { store.preferences.folioStarts?[$0.id] })
        ariadne.closeInvalidProjectPage()
    }
    private func currentFolioLibrary() throws -> ReportLibrary {
        guard let project = folioProject, project.id == folio.projectID, let grant = folio.grant,
              project.connectedFolders.contains(where: { $0.sameReadGrant(as: grant) }) else { throw nativeFailure("This folder is no longer granted to the current Project.") }
        return ReportLibrary(grant: grant, environment: store.environment)
    }
    private func openFolioPage(_ path: String, _ source: ReportLibrary) throws {
        let projectID = folioProject?.id
        try ariadne.openProjectPage(path, library: source) { [weak store, weak folio] in
            guard let projectID, folio?.projectID == projectID,
                  store?.projects.first(where: { $0.id == projectID })?.connectedFolders.contains(where: { $0.sameReadGrant(as: source.grant) }) == true else {
                throw nativeFailure("This folder is no longer granted to the current Project.")
            }
            return source
        }
        library.setDrawer(.ariadne, open: true)
    }

    /// A file link in a room's message (ProjectFileLink): only a file inside a folder shared with that
    /// room's Project, and only in Ariadne. Returns why when it can't open.
    private func openFileLink(_ url: URL, from room: UUID) -> String? {
        guard store.environment.staging else { return "Ariadne isn't part of this version of Silkwire." }
        let project = store.savedConversation(room).flatMap { room in store.projects.first { $0.id == room.projectID } }
        switch ProjectFileLink.resolve(url, in: project, environment: store.environment) {
        case .failure(let refusal): return refusal.reason
        case .success(let file):
            let projectID = project?.id, grant = file.grant
            guard ariadne.openLinkedFile(file, stillShared: { [weak store] in
                store?.projects.first { $0.id == projectID }?.connectedFolders.contains { $0.sameReadGrant(as: grant) } == true
            }) else { return "It can't be read." }
            library.setDrawer(.ariadne, open: true)
            return nil
        }
    }

    private func showFolderPermissions() {
        SettingsNavigation.shared.section = .permissions
        openSettings()
    }

    private func locateProjectsHome() {
        guard let url = ProjectLocation.pick(title: "Locate Projects home",
                                              message: "Choose the current location of your projects. Read grants are managed in Permissions.",
                                              start: nil, canCreate: false) else { return }
        do { try store.setProjectsHome(.choose(url, environment: store.environment)); folio.notice = nil }
        catch { folio.notice = error.localizedDescription }
    }

    @State private var siteQuery = ""
    @State private var showSiteResults = false
    @FocusState private var siteFocused: Bool
    @State private var returnConversation: UUID?
    /// Conversations open as silos, slid between with ‹ › (Codex's ConversationDeck).
    @AppStorage("silo.deck.v1", store: SilkwireDefaults.store) private var savedDeck = ""
    @State private var deck = ConversationDeck()
    private var availableSilos: Set<UUID> { Set(store.conversations.filter { !$0.archived && !store.isBootstrapRoom($0) }.map(\.id)) }
    private var emptyRoomsView: some View {
        VStack(spacing: 16) {
            Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 34)).foregroundStyle(.secondary)
            Text("Your rooms start here").font(.title2)
            Text("Add a teammate and start chatting. No project or folder needed.").foregroundStyle(.secondary).multilineTextAlignment(.center)
            // "Finish setting up" only when setup was opened and left unfinished, never before the first welcome.
            Button(setup.startedUnfinished ? "Finish setting up…" : "Set Up Silkwire…") { setup.presented = true }.buttonStyle(.borderedProminent).filledControl()
            Button("Teammates…") { store.connectionsPresented = true }.buttonStyle(.borderless).help("Opens Settings › Teammates: sign-ins and app defaults.")
            if let error = store.storageError { Label(error, systemImage: "externaldrive.badge.exclamationmark").foregroundStyle(.orange).textSelection(.enabled) }
        }.padding(32).frame(maxWidth: .infinity, maxHeight: .infinity).background(SilkwireTheme.canvas)
    }
    private func syncDeck() {
        let updated = SiloNavigator.synced(deck, current: store.conversation.id, available: availableSilos)
        if updated != deck { deck = updated; savedDeck = SiloNavigator.encode(updated) }
        // View state is kept for rooms that have a column, and forgotten with the column.
        roomUI.keep(Set(updated.openIDs).union([store.conversation.id]))
    }
    private func slide(_ step: SiloNavigator.Step) {
        guard let target = SiloNavigator.target(deck, step) else { return }
        let switched = store.selectConversation(target)
        if !switched { store.status = store.roomSwitchNotice ?? "Finish or stop the current reply before sliding to another room."; return }
        SiloNavigator.commit(&deck, to: target, switched: true); savedDeck = SiloNavigator.encode(deck)
    }
    private func closeSilo() {
        guard let next = SiloNavigator.closing(deck, current: store.conversation.id) else { return }
        guard store.selectConversation(next.show) else { store.status = store.roomSwitchNotice ?? "Finish or stop the current reply before closing this room's silo."; return }
        deck = next.deck; savedDeck = SiloNavigator.encode(deck)
    }
    /// The close X beside the name pills, shown once more than one column is open. The ‹ › arrows
    /// and "2 of 4" were removed (Jason: the columns themselves show where you are); ⌘⌥[ and ⌘⌥]
    /// still slide between columns for keyboard users.
    @ViewBuilder private var siloControls: some View {
        if SiloNavigator.label(deck) != nil {
            HStack(spacing: 14) {
                Group {
                    Button("Previous room") { slide(.previous) }
                        .disabled(deck.previousID == nil || !store.canOpenOtherRooms)
                        .keyboardShortcut("[", modifiers: [.command, .option])
                    Button("Next room") { slide(.next) }
                        .disabled(deck.nextID == nil || !store.canOpenOtherRooms)
                        .keyboardShortcut("]", modifiers: [.command, .option])
                }.frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
                Button { closingColumnID = store.conversation.id } label: { Image(systemName: "xmark") }
                .buttonStyle(CloseColumnButtonStyle()).disabled(!store.canOpenOtherRooms)
                .help("Close column")
                .accessibilityLabel("Close column")
                .accessibilityHint("Closes \(store.conversation.title)'s column. The room and its draft stay in the sidebar; nothing is archived or deleted.")
            }
        }
    }
    private var siteTrimmed: String { siteQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var visibleProjects: [Project] { store.projects.filter { project in
        // A fresh library's own untouched placeholder never shows as a phantom team.
        !ConversationStore.isUnusedPlaceholder(project, rooms: store.conversations)
    } }
    #if SILKWIRE_TESTING
    // Keep fixture setup outside the large SwiftUI expression so the verification
    // build type-checks this ordinary state mutation separately from the view tree.
    private func prepareAcceptanceView() {
        switch ProcessInfo.processInfo.environment["SILKWIRE_ACCEPTANCE"] {
        case "design-search": showFind = true; messageSearch = "conversation"; pauseFollowing(.design); hitIndex = 1
        case "design-paused": pauseFollowing(.design); newReplies = true
        case "design-connections": store.connectionsPresented = true
        case "design-builder": store.builderPresented = true
        case "design-project": editingProject = store.activeProject
        case "design-new": store.newConversationPresented = true
        default: break
        }
    }
    #endif
    var body: some View {
        workspaceBody
        .onChange(of: folioProject?.id) { _, _ in if folio.projectID != nil { syncFolio() } }
        .onChange(of: folioProject?.connectedFolders) { _, _ in if folio.projectID != nil { syncFolio() } else { ariadne.closeInvalidProjectPage() } }
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in
            if library.drawer == .folio {
                if let source = try? currentFolioLibrary() { folio.checkAvailability(library: source) }
                folioHomeRefresh += 1
            }
            if folio.projectID != nil { ariadne.closeInvalidProjectPage() }
        }
    }

    private var workspaceBody: some View {
        // Workbench opens over the rooms, so it never collapses the sidebar (Nov 22).
        NavigationSplitView(columnVisibility: Binding(get: { store.preferences.sidebarVisible ? .all : .detailOnly },
                                                      set: { visibility in store.setSidebarVisible(visibility != .detailOnly) })) {
            sidebarColumn
        } detail: {
            if store.isBootstrapRoom(store.conversation) { emptyRoomsView }
            else { conversationPane }
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            if #available(macOS 26.0, *) { ToolbarItem(placement: .principal) { Text(WorkspaceEnvironment.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(store.environment.stagingChrome ? SilkwireTheme.stagingTint : SilkwireTheme.ink) }.sharedBackgroundVisibility(.hidden) }
            else { ToolbarItem(placement: .principal) { Text(WorkspaceEnvironment.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(store.environment.stagingChrome ? SilkwireTheme.stagingTint : SilkwireTheme.ink) } }
        }
        .modifier(HideSystemWindowTitle())
        .background(WindowChrome())
        .toolbarBackground(.hidden, for: .windowToolbar)
        .frame(minWidth: 840, minHeight: 650)
        // While the Edit work sheet or a large screenshot is open, the window behind it is inert:
        // Tab stays inside the sheet and clicks don't reach the room.
        .disabled(workbench.editing != nil || workbench.lightbox != nil || store.nameNoticeHeld)
        .accessibilityHidden(workbench.editing != nil || workbench.lightbox != nil || store.nameNoticeHeld)
        .onAppear { if store.environment.agentTest || AgentTestWorkbench.recording { AgentTestWorkbench.library = library } }
        .onChange(of: workbench.openMessage) { _, link in
            guard let link else { return }
            workbench.openMessage = nil
            openSavedMessage(link)
        }
        .overlay { PaperGrain() }
        // The Edit work sheet and the large screenshot view cover the whole window (dimmed behind).
        .overlay { if store.environment.staging { WorkbenchOverlay(store: store, presenter: workbench) } }
        // Beta name disclosure: a library that keeps the name hidden answers this first.
        .overlay { BetaNameNoticeCover(store: store) }
        .task(id: store.conversation.projectID) {
            // The rail badge needs the saved board while the drawer is closed, too.
            guard store.environment.staging else { return }
            while !Task.isCancelled {
                workbench.refresh(store)
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .silkwireAppearance()
        .tint(store.environment.stagingChrome ? SilkwireTheme.stagingControls : SilkwireTheme.accent)
        .environment(\.filledControlTint, store.environment.stagingChrome ? nil : SilkwireTheme.filledControl)
        .sheet(item: $editingProject) { proposal in ProjectEditor(project: proposal, isNew: !store.projects.contains { $0.id == proposal.id }, store: store) }
        .onChange(of: store.connectionsPresented) { _, wanted in
            guard wanted else { return }
            SettingsNavigation.shared.section = .teammates
            openSettings()
            store.connectionsPresented = false
        }
        .sheet(item: $featureCapture) { capture in
            FeatureCaptureSheet(store: store, capture: capture, saved: { library.setDrawer(.workbench, open: true) },
                                edit: { snapshot in library.setDrawer(.workbench, open: true); workbench.editing = snapshot })
        }
        .sheet(isPresented: $store.builderPresented) { BuilderView(store: store) }
        .sheet(isPresented: $store.helpPresented) { NativeHelpView() }
        .sheet(isPresented: $aboutChrome.about) { aboutSheet }
        .sheet(isPresented: $aboutChrome.notices) { NoticesView(documents: BundledNotices.bundled()) }
        .sheet(isPresented: $aboutChrome.feedback) { feedbackSheet }
        .sheet(isPresented: Binding(get: { setup.presented && !store.nameNoticeHeld }, set: { setup.presented = $0 })) { OnboardingView(store: store, setup: setup) }
        .task { try? await Task.sleep(nanoseconds: 1_500_000_000); if store.storageError == nil, setup.shouldAutoPresent(store) { setup.presented = true } }
        .sheet(isPresented: $store.stagingInstallPresented) {
            #if SILKWIRE_SPARKLE
            Color.clear.task { store.stagingInstallPresented = false; SparkleUpdate.shared.check(store) }
            #else
            if !store.environment.preview {
                UpdateWindowView(center: updates, chooseApp: store.environment.stagingChrome ? { store.stagingInstallPresented = false; store.stagingChooseAppPresented = true } : nil,
                                 close: { store.stagingInstallPresented = false })
            }
            #endif
        }
        // Choosing an app file by hand is a Staging tool; Beta updates only through Update.
        .sheet(isPresented: $store.stagingChooseAppPresented) { if store.environment.stagingChrome { StagingInstallView(store: store) } }
        #if !SILKWIRE_SPARKLE
        .task {
            if store.environment.stagingChrome, !store.environment.agentTest {
                if updates.delivery == nil { updates.delivery = StagingUpdateDelivery(store: store) }
                updates.source = .staging(); updates.start()
            }
        }
        #endif
        .alert("Rename room", isPresented: $renaming) {
            TextField("Room name", text: $proposedTitle)
            Button("Cancel", role: .cancel) {}
            Button("Save") { store.renameConversation(proposedTitle, id: renameID) }
        }
        .sheet(isPresented: $store.newConversationPresented, onDismiss: { newProjectID = nil }) {
            NewRoomSheet(store: store, projectID: newProjectID ?? store.conversation.projectID)
        }
        .modifier(SidebarBuildPresentations(host: sidebarBuildHost))
        .modifier(CloseColumnConfirmation(id: $closingColumnID, close: closeColumn))
        .alert(RoomAction.deleteTitle(deleteID.flatMap { store.savedConversation($0)?.title } ?? "this room"), isPresented: $confirmingDeletion, presenting: deleteID) { id in
            Button("Cancel", role: .cancel) {}
            Button("Delete permanently", role: .destructive) { _ = store.deleteConversation(id) }
        } message: { _ in Text(RoomAction.deleteMessage) }
        .sheet(item: $readingBrief) { project in ProjectBriefReader(project: project) }
        .onChange(of: messageSearch) { _, _ in hitIndex = 0; if !messageSearch.isEmpty { pauseFollowing(.find); questionNav.end() } }
        .onAppear {
            resumeFollowing(.opened); composerFocusRequest = UUID()
            #if SILKWIRE_TESTING
            prepareAcceptanceView()
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SilkwireDismissEditors"))) { _ in editingProject = nil; readingBrief = nil; featureCapture = nil; setup.presented = false; store.newConversationPresented = false; store.connectionsPresented = false; store.helpPresented = false; store.builderPresented = false; store.stagingInstallPresented = false; store.stagingChooseAppPresented = false }
        .onAppear { deck = SiloNavigator.decode(savedDeck); syncDeck() }
        .onAppear { RoomUIBook.mounted = roomUI }
        .onChange(of: store.conversations.map(\.archived)) { _, _ in syncDeck() }
        // A room's reading pause, scroll, Find and open panels belong to the room (RoomUI), so
        // changing the room being written in resets none of them. A room that leaves the
        // screen is retired by syncDeck (RoomUIBook.keep), which also stops its jumps.
        // The room just opened is where you write: its row is highlighted and its box focused.
        .onChange(of: store.conversation.id) { _, _ in typingRoom = nil; syncDeck(); composerFocusRequest = UUID() }
        #if SILKWIRE_TESTING
        .onChange(of: store.status) { _, _ in
            if store.status == "Visual fixture · native rendering, no live agents" {
                if ProcessInfo.processInfo.environment["SILKWIRE_ACCEPTANCE"] == "design-context" { showContext = true }
                if ProcessInfo.processInfo.environment["SILKWIRE_ACCEPTANCE"] == "design-options" { showOptions = true }
            }
        }
        #endif
        .onChange(of: store.conversation.messages.last?.text) { _, _ in if hitIndex >= searchHits.count { hitIndex = 0 } }
    }
    @ViewBuilder private var sidebarColumn: some View {
        #if SILKWIRE_TEST_HARNESS
        if let width = Self.sidebarWidthForScreenshots { sidebar.navigationSplitViewColumnWidth(width) }
        else { sidebar.navigationSplitViewColumnWidth(min: SidebarLayout.minimumWidth, ideal: SidebarLayout.openingWidth, max: SidebarLayout.maximumWidth) }
        #else
        sidebar.navigationSplitViewColumnWidth(min: SidebarLayout.minimumWidth, ideal: SidebarLayout.openingWidth, max: SidebarLayout.maximumWidth)
        #endif
    }
    /// How far down the sidebar the room header's divider runs: the header's resting line (its top
    /// row plus padding). The Find and question bars open only on request, and don't move it.
    private var sidebarDividerY: CGFloat {
        let standard = SiloLayout.headerRowHeight + 2 * SiloLayout.headerVerticalPadding
        guard let row = headerRowBottom, let top = sidebarTop else { return standard }
        let measured = row + SiloLayout.headerVerticalPadding - top
        return measured.isFinite && measured >= 40 && measured <= 200 ? measured : standard
    }
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Sidebar fix 1 (Jason's mockup, Dec 3): Ari alone, sitting on the divider: the room
            // header's line continued across the sidebar at the same height. No word mark and no web
            // line. Fix 2 (Dec 4): she walks along it; that line is her wire. The Project/room Find
            // field stays gone; Find in a room (⌘F) is unchanged.
            Color.clear.frame(maxWidth: .infinity).frame(height: sidebarDividerY)
                .overlay(alignment: .bottom) { Rectangle().fill(SilkwireTheme.line).frame(height: AriSidebar.dividerThickness) }
                .overlay(alignment: .top) { AriOnDivider(lineY: sidebarDividerY, reduceMotion: store.preferences.reduceMotion) }
            HStack {
                Text("PROJECTS").font(.sidebar(10, weight: .semibold)).tracking(1.4).foregroundStyle(.secondary)
                Spacer()
                Button { editingProject = store.newProjectDraft() } label: { Label("Create", systemImage: "plus") }.buttonStyle(.borderless).font(.sidebar(11)).disabled(!store.canChangeConversation).help("Create Project")
            }.padding(.horizontal, 18).padding(.top, 18).padding(.bottom, 12)
            ScrollView {
                // Beta 14: one layout before and after a Project exists (Eve's Dec 7 mockup). Chats
                // started without a Project sit in the same card, just without a Project row; the
                // first Project adds its own row and card below. Nothing is moved or merged.
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(sidebarCards) { project in projectCard(project) }
                }.padding(.horizontal, 10).padding(.bottom, 16)
            }
            Toggle("Show archived rooms", isOn: $showArchived).toggleStyle(.checkbox).font(.sidebar(10)).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.bottom, 12)
            sidebarFooter
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { sidebarTop = $0 }
        .background(LinearGradient(colors: [SilkwireTheme.sidebar, SilkwireTheme.sidebarFloor], startPoint: .top, endPoint: .bottom))
    }
    /// The cards the sidebar draws. With no Project yet (a fresh library's own placeholder), the
    /// placeholder still draws its empty card, so the sections never disappear.
    private var sidebarCards: [Project] {
        let visible = visibleProjects
        if visible.isEmpty, let project = store.activeProject { return [project] }
        return visible
    }
    /// A card with no Project row: the folder-free chats, or the fresh library's placeholder.
    /// Sidebar build: every card has its Project header now, the folder-free one included.
    private func hasProjectRow(_ project: Project) -> Bool { true }
    /// The header's name. A Project nobody named yet (the fresh library's placeholder, or setup's
    /// folder-free "Chats") reads "My Project" until it is renamed.
    private func shownName(_ project: Project) -> String { SidebarProjectName.shown(project, unusedPlaceholder: ConversationStore.isUnusedPlaceholder(project, rooms: store.conversations)) }
    private func rooms(_ project: Project) -> [Conversation] {
        // Sidebar build: oldest on top, in the order they were made. Activity, replies, drafts and
        // selection never move a row.
        SidebarOrder.byCreation(store.conversations.filter { $0.projectID == project.id && (showArchived || !$0.archived) && !store.isBootstrapRoom($0) })
    }
    private func projectCard(_ project: Project) -> some View {
        let projectRow = hasProjectRow(project)
        return VStack(alignment: .leading, spacing: 0) {
            if projectRow {
                HStack(spacing: 0) {
                    Button { store.toggleProject(project.id) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: project.expanded ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary).frame(width: 10)
                            ProjectIcon(project: project, size: 19)
                            Text(shownName(project)).font(.sidebar(13, weight: .regular)).foregroundStyle(SilkwireTheme.project(project.color)).lineLimit(1)
                            Spacer(minLength: 2)
                        }.padding(.leading, 10).padding(.vertical, 13).contentShape(Rectangle())
                    }.buttonStyle(.plain).sidebarLinkPointer().accessibilityLabel("\(project.expanded ? "Collapse" : "Expand") \(shownName(project))")
                    // The menu is its own button with no arrow of its own, so it never reads as the
                    // expand arrow on the left (Polish 1). It sits in the same column as every row's •••.
                    Menu {
                        Button("New room") { openNewConversation(in: project) }.disabled(!store.canChangeConversation)
                        Button("Rename…") { proposedProjectName = shownName(project); renamingProject = project }.disabled(!store.canChangeConversation)
                        // Fix 2 (Dec 4): the brief, to read, from its own Project (it was the top bar's pin).
                        // Opens no editor and switches no room.
                        Button("Project Brief") { readingBrief = project }
                        Button("Edit Project…") { editingProject = project }.disabled(!store.canChangeConversation)
                    } label: { SidebarMenuGlyph() }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .sidebarMenuPill()
                        .frame(width: SidebarLayout.menuColumn)
                        .help("Project options").accessibilityLabel("Project options for \(shownName(project))")
                        .accessibilityIdentifier("sidebar.projectMenu." + project.id.uuidString)
                }.padding(.trailing, 4)
            }
            if !projectRow || project.expanded { cardSections(project, projectRow: projectRow) }
        }.background(project.id == store.conversation.projectID ? SilkwireTheme.panel : Color.clear, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(project.id == store.conversation.projectID ? SilkwireTheme.midnightEdge : Color.clear, lineWidth: 1))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(SilkwireTheme.line))
        .accessibilityIdentifier("sidebar.card." + project.id.uuidString)
    }
    /// Agents & Rooms, the border between, and Collaboration Rooms: always all three, each
    /// section with its own minimum height (Jason, after the Dec 7 mockup).
    /// Sidebar build: one row per teammate, their extra sessions nested under it; rooms made as
    /// rooms under Collaboration Rooms. Both in creation order, oldest first.
    private func cardSections(_ project: Project, projectRow: Bool) -> some View {
        let visibleRooms = rooms(project)
        let sessions = visibleRooms.filter { $0.sidebarAgent != nil }
        // Each teammate's sessions together, the teammate whose first session is oldest first.
        let order = SidebarOrder.sessionAgents(sessions)
        let representedAgents = Set(order)
        // Someone picked for the Project who is also in one of its rooms is one teammate, not two (Hedy, Dec 11).
        let team = store.sidebarTeam(project)
        let listed = representedAgents.union(team)
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                SidebarSectionTitle(title: "Agents & Rooms").padding(.leading, SidebarSectionTitle.inset).padding(.bottom, 4)
                ForEach(order, id: \.self) { agent in
                    agentSessions(agent, project: project, sessions: sessions.filter { $0.sidebarAgent == agent })
                }
                ForEach(team.filter { !representedAgents.contains($0) }, id: \.self) { agent in
                    sidebarParticipant(agent, name: names[agent] ?? agent, project: project.id)
                }
                ForEach(remoteMembers(project).filter { !listed.contains($0.agent) }) { remote in
                    sidebarParticipant(remote.agent, name: remote.name, project: project.id)
                }
                ForEach(store.openRouterSidebarSeats(project.id).filter { !listed.contains($0.agent) }, id: \.agent) { router in
                    sidebarParticipant(router.agent, name: router.name, project: project.id)
                }
            }
            .padding(.top, projectRow ? 0 : 14)
            .frame(maxWidth: .infinity, minHeight: SidebarLayout.agentsMinHeight - (projectRow ? 14 : 0), alignment: .topLeading)
            .accessibilityElement(children: .contain).accessibilityIdentifier("sidebar.agents." + project.id.uuidString)
            // The border between the two sections, kept even when both are empty.
            Rectangle().fill(SilkwireTheme.line).frame(height: 1).padding(.leading, SidebarSectionTitle.inset).padding(.trailing, 12).padding(.top, 6)
                .accessibilityIdentifier("sidebar.sectionBorder." + project.id.uuidString)
            VStack(alignment: .leading, spacing: 2) {
                // "+ New room" keeps its words, and its clear space from the card's edge, at every
                // sidebar width. When they don't both fit, the heading shortens first.
                HStack(spacing: 2) {
                    SidebarSectionTitle(title: "Collaboration Rooms").lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    Button { newRoomFromSection(project) } label: {
                        HStack(spacing: 2) { Image(systemName: "plus").font(.sidebar(10, weight: .semibold)); Text("New room").fixedSize() }.font(.sidebar(11.5))
                            .fixedSize().contentShape(Rectangle())
                    }.buttonStyle(.borderless).help("New room in \(shownName(project))").accessibilityLabel("New room in \(shownName(project))").disabled(!store.canChangeConversation)
                    .accessibilityIdentifier("sidebar.newRoom." + project.id.uuidString)
                    .layoutPriority(1)
                }.padding(.leading, SidebarSectionTitle.inset).padding(.trailing, SidebarLayout.newRoomTrailing).padding(.top, 12).padding(.bottom, 5)
                ForEach(visibleRooms.filter { $0.sidebarAgent == nil }) { room in conversationRow(room) }
            }
            .frame(maxWidth: .infinity, minHeight: SidebarLayout.roomsMinHeight, alignment: .topLeading)
            .accessibilityElement(children: .contain).accessibilityIdentifier("sidebar.rooms." + project.id.uuidString)
        }.padding(.bottom, 10)
    }
    /// Collaboration Rooms' +. A Project with only one teammate can't make a room of several yet:
    /// a short choice opens instead of the New Room form (item 4). Counts the Project's teammates,
    /// not who is online.
    private func newRoomFromSection(_ project: Project) {
        let team = store.projectTeammates(project.id)
        if team.count == 1, let only = team.first { oneTeammateChoice = SidebarOneTeammateChoice(project: project.id, agent: only, name: names[only] ?? only) }
        else { openNewConversation(in: project) }
    }
    private func nestKey(_ agent: String, _ project: UUID) -> String { project.uuidString + "/" + agent }
    /// One teammate's row (standing for their first session) and their other sessions nested
    /// under it. More than `SidebarLayout.nestLimit` fold away behind the row's chevron; the
    /// one being written in always shows.
    @ViewBuilder private func agentSessions(_ agent: String, project: Project, sessions: [Conversation]) -> some View {
        if let first = sessions.first {
            let nested = Array(sessions.dropFirst())
            let key = nestKey(agent, project.id)
            let folds = nested.count > SidebarLayout.nestLimit
            let open = !folds || openNests.contains(key)
            directRoomRow(first, project: project, nest: folds ? (nested.count, open, { if openNests.contains(key) { openNests.remove(key) } else { openNests.insert(key) } }) : nil)
            ForEach(Array(nested.enumerated()), id: \.element.id) { index, room in
                if open || room.id == highlightedRoomID { nestedSessionRow(room, agent: agent, position: index + 2) }
            }
        }
    }
    @ViewBuilder private func nestedSessionRow(_ room: Conversation, agent: String, position: Int) -> some View {
        let activity = store.sidebarRoomActivity(room)
        if let firstStall = activity.firstStall {
            SidebarStallClock(firstStall: firstStall) { now in nestedSessionRow(room, agent: agent, position: position, status: activity.status(at: now)) }
        } else {
            nestedSessionRow(room, agent: agent, position: position, status: activity.steady)
        }
    }
    private func nestedSessionRow(_ room: Conversation, agent: String, position: Int, status: SidebarRoomStatus) -> some View {
        SidebarNestedSessionRow(roomID: room.id, label: SidebarSessionLabel.label(room, name: names[agent] ?? agent, position: position),
                                selected: highlightedRoomID == room.id, status: status,
                                dimmed: status.light != .problem && room.id != store.conversation.id && !store.canOpenOtherRooms,
                                agentTest: store.environment.agentTest,
                                open: { openFromSidebar(room.id, question: status.question) },
                                roomActions: { AnyView(conversationActions(room)) })
    }
    /// "New chat with <agent>": a new session under their row, the nest unfolded, the new one open.
    private func newChat(with agent: String, project: UUID) {
        typingRoom = nil
        guard store.canChangeConversation else { store.refuseRoomOpen("Finish or stop the current reply before starting a new chat."); return }
        guard store.newChat(with: agent, in: project) else {
            if store.roomSwitchNotice == nil { store.status = "Couldn't start a new chat with \(names[agent] ?? agent). Nothing was sent." }
            return
        }
        openNests.insert(nestKey(agent, project))
        composerFocusRequest = UUID()
    }
    private func sidebarParticipant(_ agent: String, name: String, project: UUID) -> some View {
        let router = OpenRouterSeat.owns(agent)
        let here = !router && project == store.conversation.projectID && store.openRoomState.disconnected.contains(agent)
        return SidebarParticipantRow(agent: agent, name: name, accountAction: router ? nil : store.sidebarAccountAction(agent),
                              connections: router ? store.openRouterSidebarLines(agent, project: project) : store.sidebarConnectionDetails(agent, project: project),
                              disconnectedHere: here, reconnect: here ? { [store] in store.retryTeammate(agent, in: store.conversation.id) } : nil,
                              // Beta 16: the name opens their one-on-one: made on the first click, reopened after.
                              openRoom: { openOneOnOneFromSidebar(agent, project: project) },
                              openHelp: store.oneOnOneOffer(for: agent, in: project).help,
                              agentTest: store.environment.agentTest,
                              newChat: { newChat(with: agent, project: project) },
                              menuRequest: newChatMenu?.key == nestKey(agent, project) ? newChatMenu?.request ?? 0 : 0,
                              newChatHighlighted: newChatMenu?.key == nestKey(agent, project),
                              menuClosed: { if newChatMenu?.key == nestKey(agent, project) { newChatMenu = nil } }) { close in
            teammateActions(agent, close: close, openRoomHere: project == store.conversation.projectID)
        }
    }
    /// Remote teammates who are recipients in at least one of this Project's rooms.
    private func remoteMembers(_ project: Project) -> [RemoteOpenClawConnection] {
        let rooms = store.conversations.filter { $0.projectID == project.id } + (store.conversation.projectID == project.id ? [store.conversation] : [])
        let members = Set(rooms.flatMap { $0.remoteParticipants ?? [] })
        return RemoteOpenClawCatalog.records.filter { members.contains($0.agent) }
    }
    /// Sidebar build: the one-teammate choice, Rename Project and the return to room setup, kept
    /// out of the body's long modifier chain so it still type-checks.
    private var sidebarBuildHost: SidebarBuildPresentations.Host {
        SidebarBuildPresentations.Host(
            choice: $oneTeammateChoice, renaming: $renamingProject, proposedName: $proposedProjectName, ready: roomSetupWatch,
            anotherChat: { choice in oneTeammateChoice = nil; showNewChatControl(choice) },
            addTeammate: { choice in oneTeammateChoice = nil; addTeammateThenRoom(choice) },
            rename: { project, name in renameProject(project, to: name) },
            roomSetupReady: {
                guard let pending = roomSetupAfterAdding else { return }
                roomSetupAfterAdding = nil
                newProjectID = pending.project; store.newConversationPresented = true
            })
    }
    private func openNewConversation(in project: Project) {
        newProjectID = project.id; store.newConversationPresented = true
    }
    /// "Another chat with …": the teammate's own •••, opened with "New chat with …" highlighted, so
    /// the person sees the real control. Their Project's card opens first if it was folded.
    private func showNewChatControl(_ choice: SidebarOneTeammateChoice) {
        if let project = store.projects.first(where: { $0.id == choice.project }), !project.expanded { store.toggleProject(project.id) }
        let request = (newChatMenu?.request ?? 0) + 1
        Task { @MainActor in
            // After the sheet has gone: a popover can't open under a closing sheet.
            try? await Task.sleep(for: .milliseconds(450))
            newChatMenu = (nestKey(choice.agent, choice.project), request)
        }
    }
    /// "Add a teammate…": Settings › Teammates on Add a teammate. Room setup comes back by itself
    /// once someone new is connected in this Project.
    private func addTeammateThenRoom(_ choice: SidebarOneTeammateChoice) {
        roomSetupAfterAdding = (choice.project, Set(store.projectTeammates(choice.project) + store.availableRoomTeammates(in: choice.project)))
        SettingsNavigation.shared.section = .teammates
        SettingsNavigation.shared.addTeammatePending = true
        openSettings()
    }
    /// True once a teammate who wasn't here when Add a teammate… was chosen is connected in that Project.
    private var roomSetupWatch: Bool {
        guard let pending = roomSetupAfterAdding else { return false }
        let now = store.projectTeammates(pending.project) + store.availableRoomTeammates(in: pending.project)
        return now.contains { !pending.before.contains($0) && store.accountMarker($0) == .signedIn }
    }
    private func renameProject(_ project: Project, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var current = store.projects.first(where: { $0.id == project.id }) else { return }
        guard trimmed != current.name else { return }
        current.name = trimmed
        if !store.updateProject(current, reconnect: false), store.roomSwitchNotice == nil { store.status = "Couldn't rename the Project. Nothing else changed." }
    }
    /// The room's own commands (fix 2, Dec 4: moved here from the top bar's "…⌄" menu). Each acts on
    /// `room`, the room right-clicked, whichever room is open.
    @ViewBuilder private func conversationActions(_ room: Conversation, close: @escaping () -> Void = {}) -> some View {
        ForEach(RoomAction.menu, id: \.self) { action in
            switch action {
            case .rename:
                Button(action.title(archived: room.archived)) { close(); renameID = room.id; proposedTitle = room.title; renaming = true }.disabled(!store.canChangeConversation)
            case .archive:
                Button(action.title(archived: room.archived)) { close(); _ = store.archiveConversation(room.id, archived: !room.archived) }.disabled(!store.canChangeConversation)
            case .exportMarkdown:
                Button(action.title(archived: room.archived)) { close(); store.exportConversation(room.id) }.disabled(store.storageError != nil)
            case .deletePermanently:
                Divider()
                Button(action.title(archived: room.archived), role: .destructive) { close(); deleteID = room.id; confirmingDeletion = true }.disabled(!store.canChangeConversation)
            }
        }
    }
    /// A teammate's first session: their row. Same live status as any other room's, as badges.
    @ViewBuilder private func directRoomRow(_ room: Conversation, project: Project, nest: (count: Int, open: Bool, toggle: () -> Void)?) -> some View {
        let activity = store.sidebarRoomActivity(room)
        if let firstStall = activity.firstStall {
            SidebarStallClock(firstStall: firstStall) { now in
                directRoomRow(room, project: project, nest: nest, status: activity.status(at: now))
            }
        } else {
            directRoomRow(room, project: project, nest: nest, status: activity.steady)
        }
    }

    @ViewBuilder private func directRoomRow(_ room: Conversation, project: Project, nest: (count: Int, open: Bool, toggle: () -> Void)?, status: SidebarRoomStatus) -> some View {
        if let agent = room.sidebarAgent {
            let router = OpenRouterSeat.owns(agent)
            let name = names[agent] ?? agent
            let key = nestKey(agent, project.id)
            SidebarParticipantRow(agent: agent, name: name,
                accountAction: router ? nil : store.sidebarAccountAction(agent),
                connections: router ? store.openRouterSidebarLines(agent, project: project.id) : store.sidebarConnectionDetails(agent, project: project.id),
                // Disconnected only where a session is (or was) live: the open chat, a column or a parked
                // room. A chat nobody has opened since launch is just closed, not a problem.
                disconnectedHere: (room.id == store.conversation.id || store.liveSeats(in: room.id) != nil) && store.hasDisconnectedSeat(agent, in: room.id),
                reconnect: { store.retryTeammate(agent, in: room.id) },
                roomID: room.id, roomTitle: room.title,
                selected: highlightedRoomID == room.id,
                openRoom: { openFromSidebar(room.id, question: status.question) },
                status: status, archived: room.archived,
                dimmed: status.light != .problem && room.id != store.conversation.id && !store.canOpenOtherRooms,
                agentTest: store.environment.agentTest,
                roomActions: { AnyView(conversationActions(room)) },
                newChat: { newChat(with: agent, project: project.id) },
                menuRequest: newChatMenu?.key == key ? newChatMenu?.request ?? 0 : 0,
                newChatHighlighted: newChatMenu?.key == key,
                menuClosed: { if newChatMenu?.key == key { newChatMenu = nil } },
                nest: nest) { close in
                    // Person actions only (Beta 16). Connection controls act on the open room, so
                    // they're offered only on that room's own row (Codex, Dec 11).
                    teammateActions(agent, close: close, openRoomHere: room.id == store.conversation.id)
                }
        }
    }

    @ViewBuilder private func conversationRow(_ room: Conversation) -> some View {
        let activity = store.sidebarRoomActivity(room)
        if let firstStall = activity.firstStall {
            SidebarStallClock(firstStall: firstStall) { now in
                conversationRow(room, status: activity.status(at: now))
            }
        } else {
            conversationRow(room, status: activity.steady)
        }
    }

    /// Sidebar build: one line, always the same height. The highlight sits inside the card's border
    /// and holds the row's •••.
    private func conversationRow(_ room: Conversation, status: SidebarRoomStatus) -> some View {
        HStack(spacing: 0) {
            sidebarRoomButton(room, status: status)
            Menu { conversationActions(room) } label: { SidebarMenuGlyph() }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .sidebarMenuPill()
                .frame(width: SidebarLayout.menuColumn)
                .help("Room options").accessibilityLabel("Options for \(room.title)")
                .accessibilityIdentifier("sidebar.roomMenu." + room.id.uuidString)
        }
        .frame(height: SidebarLayout.roomRowHeight)
        .background { if store.environment.agentTest { AgentTestRowProbe(room: room.id, highlighted: room.id == highlightedRoomID) } }
        .sidebarRowHighlight(selected: room.id == highlightedRoomID)
    }

    private func sidebarRoomButton(_ room: Conversation, status: SidebarRoomStatus) -> some View {
        Button { openFromSidebar(room.id, question: status.question) } label: {
            HStack(spacing: 6) {
                Text((room.archived ? "Archived · " : "") + room.title).font(.sidebar(12, weight: room.id == highlightedRoomID ? .semibold : .regular)).foregroundStyle(room.id == store.conversation.id ? SilkwireTheme.ink : SilkwireTheme.ink.opacity(0.76)).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Writing and unread (and a question or a problem) as badges on this line.
                if SidebarRowBadges.any(status) { SidebarRowBadges(status: status) }
            }
            // The whole row, indent included, is one click target (Nov 21).
            .padding(.leading, SidebarSectionTitle.inset - SidebarLayout.highlightInset).padding(.trailing, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }.buttonStyle(SidebarRowButtonStyle())
        // Never disable the row: a blocked switch must still reach selectConversation, which
        // keeps the current room open and says why (Codex review, Nov 22). Dim it instead.
        .opacity(status.light != .problem && room.id != store.conversation.id && !store.canOpenOtherRooms ? 0.55 : 1)
        .contextMenu { conversationActions(room) }
        .accessibilityLabel(room.title + (room.id == highlightedRoomID ? ", selected, " : ", ") + status.rowSpoken)
        .help(room.title + "\n" + status.rowSpoken)
        .accessibilityIdentifier("sidebar.room." + room.id.uuidString)
    }
    /// One click on a sidebar room opens it (or focuses it when it is already open) and moves
    /// the highlight there at once (Rooms round, Nov 21). The highlight used to stay on a
    /// column typed in earlier, and a click while the open room was connecting did nothing.
    private func openFromSidebar(_ id: UUID, question: UUID?) {
        typingRoom = nil
        guard id == store.conversation.id || store.selectConversation(id) else { return }
        guard let question, roomMessages.contains(where: { $0.id == question && $0.ask?.isOpen == true }) else {
            composerFocusRequest = UUID()
            return
        }
        messageSearch = ""; showFind = false
        questionReach = nil
        questionNav.reveal(question)
        pauseFollowing(.question)
        questionScroll = UUID()
    }
    private var sidebarFooter: some View {
        VStack(spacing: 13) {
            Rectangle().fill(SilkwireTheme.line).frame(height: 1)
            SetupReminderCard(setup: setup)
            HStack(spacing: 9) {
                JasonAvatar(size: 30)
                VStack(alignment: .leading, spacing: 3) { Text(setup.displayName).font(.sidebar(12, weight: .semibold)); Text("Your workspace").font(.sidebar(10)).foregroundStyle(.secondary) }
                Spacer()
                Button { store.setChime(!store.preferences.completionChime) } label: { Image(systemName: store.preferences.completionChime ? "bell" : "bell.slash").foregroundStyle(store.preferences.completionChime ? SilkwireTheme.accent : Color.secondary) }.buttonStyle(.borderless).help(store.preferences.completionChime ? "Completion chime on · click to mute" : "Completion chime off · click to enable").accessibilityLabel(store.preferences.completionChime ? "Mute completion chime" : "Enable completion chime").disabled(store.storageError != nil)
            }
            Button { store.connectionsPresented = true } label: { Label("Teammates", systemImage: "slider.horizontal.3") }.help("Opens Settings › Teammates: sign-ins and app defaults.").buttonStyle(.borderless).font(.sidebar(11)).frame(maxWidth: .infinity, alignment: .leading)
            SubscriptionHUD(store: store)
            if let note = updates.restartNote { UpdateRestartNoteView(note: note) { updates.restartNote = nil } }
            // The gaps give way first, so this line never holds the sidebar wider than its minimum.
            HStack(spacing: 2) {
                SettingsLink { HStack(spacing: 4) { Image(systemName: "gearshape"); Text("Settings").lineLimit(1).fixedSize() } }.buttonStyle(.borderless).font(.sidebar(11))
                Spacer(minLength: 2)
                #if SILKWIRE_SPARKLE
                Button { SparkleUpdate.shared.check(store) } label: {
                    Label("Update", systemImage: "arrow.down.circle").lineLimit(1).fixedSize()
                }.buttonStyle(.borderless).font(.sidebar(11)).disabled(!store.environment.staging || store.storageError != nil)
                    .accessibilityLabel("Update Silkwire")
                #else
                if store.environment.stagingChrome, updates.available != nil { UpdateAvailablePill { store.stagingInstallPresented = true } } else {
                    Button { store.stagingInstallPresented = true } label: { HStack(spacing: 4) { Image(systemName: "arrow.down.circle"); Text("Update").lineLimit(1).fixedSize() } }.buttonStyle(.borderless).font(.sidebar(11)).disabled(!store.environment.stagingChrome || store.storageError != nil).help(store.environment.stagingChrome ? "Review and install a prepared Silkwire update (backup and confirmation first)" : "Updates are not available in this app yet").accessibilityLabel("Update Silkwire")
                }
                #endif
                Spacer(minLength: 2)
                Button { store.helpPresented = true } label: { HStack(spacing: 4) { Image(systemName: "questionmark.circle"); Text("Help").lineLimit(1).fixedSize() } }.buttonStyle(.borderless).font(.sidebar(11))
            }.foregroundStyle(.secondary)
        }.padding(.horizontal, 17).padding(.bottom, 17)
        // Its wrapping lines are never measured narrower than this: at almost no width one line counts as
        // dozens, which held the whole window's content too tall and pushed this footer off a short window.
        .frame(minWidth: SidebarLayout.minimumWidth)
    }
    // The chat columns and the right-side tab rail. Future, Workbench, Alexandria and Ariadne each open as
    // the same drawer over the rooms, beside the rail (Panels 1): the rooms underneath keep their
    // width, scroll position, wrapping and drafts while it's open and after it closes.
    private var conversationPane: some View {
        GeometryReader { outer in
            HStack(spacing: 0) {
                conversationColumn()
                    // A conversation never squeezes narrower than this (Jason: a minimum
                    // to match the maximum), so the composer and replies are never crushed;
                    // side-by-side columns use the same minimum.
                    .frame(minWidth: SiloLayout.minimumColumnWidth)
                AlexandriaRail(state: library, featuresEnabled: store.environment.staging, workbenchYouUp: workbench.youUp, browserEnabled: store.environment.staging)
            }
            // The rail selects one panel at a time.
            .overlay(alignment: .trailing) {
                ZStack(alignment: .trailing) { sidePanel(detailWidth: outer.size.width) }
                    .animation(.easeOut(duration: 0.18), value: library.drawer)
            }
        }
    }
    @State private var siloComposerHeight: CGFloat = 0
    /// The one open drawer, if any: Future, Workbench, Alexandria or Ariadne, all placed the same way.
    @ViewBuilder private func sidePanel(detailWidth: CGFloat) -> some View {
        switch library.drawer {
        case .future:
            FuturePanel(future: future, store: store, detailWidth: detailWidth, focusedItem: library.futureItem, openInAlexandria: { id in
                withAnimation(.easeOut(duration: 0.18)) { library.show(page: id) }
            }, close: { withAnimation(.easeOut(duration: 0.18)) { library.setDrawer(.future, open: false) } })
            .panelDrawerPlacement(headerHeight: conversationHeaderHeight)
        case .workbench where store.environment.staging:
            WorkbenchPanel(store: store, detailWidth: detailWidth, close: { library.setDrawer(.workbench, open: false) },
                           showFutureItem: { library.showFutureItem($0) })
                .environment(\.openURL, OpenURLAction { url in
                    library.open(link: url, pages: store.libraryPages) ? .handled : .discarded
                })
                .panelDrawerPlacement(headerHeight: conversationHeaderHeight)
        case .alexandria:
            AlexandriaDrawerPanel(store: store, state: library, detailWidth: detailWidth,
                                  close: { withAnimation(.easeOut(duration: 0.18)) { library.setDrawer(.alexandria, open: false) } })
                .panelDrawerPlacement(headerHeight: conversationHeaderHeight)
        case .folio where store.environment.staging:
            FolioDrawerPanel(detailWidth: detailWidth) { folioPanel }
            .panelDrawerPlacement(headerHeight: conversationHeaderHeight)
            .onAppear { syncFolio() }
        case .ariadne where store.environment.staging:
            AriadnePanel(browser: ariadne, detailWidth: detailWidth,
                         close: { withAnimation(.easeOut(duration: 0.18)) { library.setDrawer(.ariadne, open: false) } })
                .panelDrawerPlacement(headerHeight: conversationHeaderHeight)
        default:
            EmptyView()
        }
    }
    private var folioPanel: some View {
            FolioPanel(model: folio, folders: FolioModel.folders(in: folioProject, environment: store.environment),
                       home: store.preferences.projectsHome, homeRefresh: folioHomeRefresh,
                       library: currentFolioLibrary, choose: { folder in
                folio.choose(folder, environment: store.environment)
                if let id = folioProject?.id { store.setFolioStart(folio.start, project: id) }
            }, locateHome: locateProjectsHome, showPermissions: showFolderPermissions, attach: { attachment in
                guard let room = folioRoom, !room.archived, store.storageError == nil else { throw nativeFailure("This draft is unavailable.") }
                try store.addAttachment(attachment, to: room.id)
            }, openPage: openFolioPage, close: { library.setDrawer(.folio, open: false) })
    }
    /// Chat column width Jason chose by dragging (remembered between launches).
    @AppStorage("silo.width", store: SilkwireDefaults.store) private var siloPreferredWidth = Double(SiloLayout.defaultSiloWidth)
    @AppStorage("room.width.v1", store: SilkwireDefaults.store) private var roomPreferredWidth = Double(SiloLayout.defaultRoomWidth)
    @State private var siloDragStart: Double?
    /// Every open room keeps its position; narrow windows can scroll sideways instead of hiding rooms.
    private var openSiloConversations: [Conversation] {
        let ids = deck.openIDs.isEmpty ? [store.conversation.id] : deck.openIDs
        // The room on screen is drawn even when archived: a link or search can open an archived
        // room (a room's condensed part), shown read-only with its own notice.
        return ids.compactMap { id in store.conversations.first { $0.id == id && (!$0.archived || $0.id == store.conversation.id) && !store.isBootstrapRoom($0) } }
    }
    private func askActions(for message: Message) -> JasonAskChoices.Actions {
        let id = message.id, room = store.conversation.id
        return JasonAskChoices.Actions(choose: { [store] in store.clickChoice(id, choice: $0, in: room) },
                                       write: { [store] in store.answerAskInOwnWords(id, in: room); composerFocusRequest = UUID() },
                                       dismiss: { [store] in store.clickDismiss(id, in: room) },
                                       undo: { [store] in store.undoClick(id) }, reopen: { [store] in store.reopenAsk(id, in: room) })
    }
    /// A live pane's question controls: every one names the pane's room, never focus.
    private func paneAskActions(for message: Message, in room: UUID) -> JasonAskChoices.Actions {
        let id = message.id
        return JasonAskChoices.Actions(choose: { [store] in store.clickChoice(id, choice: $0, in: room) },
                                       write: { [store, companionFlush, roomUI] in companionFlush.flushes[room]?(); store.answerAskInOwnWords(id, in: room); roomUI.ui(room).composerFocusRequest = UUID() },
                                       dismiss: { [store] in store.clickDismiss(id, in: room) },
                                       undo: { [store] in store.undoClick(id) }, reopen: { [store] in store.reopenAsk(id, in: room) })
    }
    /// The room being written in, as a column. The same view as every other column
    /// (RoomColumn); what it is handed here is the open room's own live fields.
    private func openSilo(width: CGFloat) -> RoomColumn {
        let room = store.conversation
        return RoomColumn(store: store, conversation: room, state: store.openRoomState, ui: ui, isOpen: true, isWriting: highlightedRoomID == room.id, width: width, readingFocused: highlightedRoomID == room.id, onReadFocus: { typingRoom = nil },
                          rename: { renameID = room.id; proposedTitle = room.title; renaming = true },
                          askActions: { askActions(for: $0) }, captureFeature: { featureCapture = $0 }, openFileLink: { openFileLink($0, from: $1) },
                          headerTrailing: AnyView(Group {
                              if !store.runningBackgroundJobs.isEmpty { BackgroundJobSummary(cards: store.runningBackgroundJobs, reduceMotion: store.preferences.reduceMotion).font(.caption2) }
                          }),
                          strips: AnyView(openStrips), pills: recipientPills, closeControl: AnyView(siloControls),
                          notices: AnyView(openNotices), field: AnyView(openField), thumbnails: AnyView(openThumbnails), controls: AnyView(openControls), boxFooter: AnyView(openQueued),
                          resizeGrip: AnyView(ResizeGrip().offset(x: 6).gesture(siloResizeGesture).accessibilityLabel("Resize chat column")),
                          composerMeasured: { height in if siloComposerHeight != height { siloComposerHeight = height } })
    }
    /// Another open room, as a column: the same view as the room being written in
    /// (RoomColumn), with its own conversation, writing space, recipients, settings, close
    /// button and scroll position. What it is handed here is bound to `other`, never to
    /// keyboard focus or to the room open beside it.
    private func companionSilo(_ other: Conversation, width: CGFloat) -> RoomColumn {
        let pane = roomUI.ui(other.id)
        let live = store.livePanes
        return RoomColumn(store: store, conversation: other, state: store.columnState(other.id) ?? store.openRoomState, ui: pane, isOpen: false, isWriting: highlightedRoomID == other.id, width: width, readingFocused: highlightedRoomID == other.id, onReadFocus: { typingRoom = other.id },
                          rename: { renameID = other.id; proposedTitle = other.title; renaming = true },
                          askActions: { message in live ? paneAskActions(for: message, in: other.id) : nil }, captureFeature: { featureCapture = $0 }, openFileLink: { openFileLink($0, from: $1) },
                          headerTrailing: AnyView(Group {
                              // Live panes (Staging setting): this room works right here; nothing moves.
                              if live {
                                  Button("Open") { switchToSilo(other.id) }.buttonStyle(.borderless).font(.caption)
                                      .help("Make this the main room. Both keep working; nothing is restarted or resent.")
                              } else {
                                  Button("Write here") { switchToSilo(other.id) }.buttonStyle(.borderless).font(.caption)
                                      .disabled(!store.canChangeConversation).help("Move typing to this room")
                              }
                          }),
                          strips: AnyView(Group {
                              if let web = store.webAccess { WebFenceStrip(center: web) }
                              if let center = store.computer { ComputerTaskStrip(center: center, conversationID: other.id.uuidString.lowercased(), room: other) }
                          }),
                          pills: RoomPaneControls.pills(store: store, room: other.id),
                          closeControl: AnyView(Button { closingColumnID = other.id } label: {
                              Image(systemName: "xmark")
                          }.buttonStyle(CloseColumnButtonStyle())
                              .help("Close column")
                              .accessibilityLabel("Close column")
                              .accessibilityHint("Closes \(other.title)'s column. The room and its draft stay in the sidebar; nothing is archived or deleted.")
                              .accessibilityIdentifier("room.column.close")),
                          notices: AnyView(EmptyView()),
                          // Its own live writing space (Jason): type here any time, even while the
                          // other conversation is replying. Send moves you here and sends it.
                          field: AnyView(NativeComposer(text: Binding(get: { store.conversations.first { $0.id == other.id }?.draft ?? "" }, set: { store.setDraft($0, for: other.id) }),
                           enabled: store.storageError == nil && !other.archived, textCompletion: store.preferences.textCompletion, automaticCorrection: store.preferences.automaticCorrection, returnSends: store.preferences.returnSends,
                           focusRequest: pane.composerFocusRequest,
                           focusOnMount: false,
                           addURLs: { store.addAttachments($0, to: other.id) },
                           addImage: { image in
                               do { try store.addAttachment(Attachment.fromImage(image), to: other.id) } catch { store.status = error.localizedDescription }
                           },
                           send: { if store.livePanes { typingRoom = other.id; companionFlush.flushes[other.id]?(); store.send(in: other.id) } else { sendFromCompanion(other.id) } }, owner: other.id,
                           commitDraft: { [weak store] text, id in store?.setDraft(text, for: id) },
                           // Typing here (also after tabbing in) moves only the sidebar highlight.
                           onTyping: store.livePanes ? { if typingRoom != other.id { typingRoom = other.id } } : nil,
                           registerFlush: { [companionFlush, weak store] flush in
                               companionFlush.flushes[other.id] = flush
                               store?.paneComposerFlush = { [companionFlush] id in companionFlush.flushes[id]?() }
                           },
                           // Clicking here makes this the main conversation when nothing is
                           // replying (Jason: no arrows). Mid-reply it stays a draft space.
                           // A live pane is never activated by a click or by focus; a click only
                           // moves the sidebar highlight to it (Jason: the highlight follows typing).
                           onActivate: store.livePanes ? { typingRoom = other.id } : { activateCompanion(other.id) },
                           escape: store.livePanes ? { store.escapePressed(in: other.id, isRepeat: NSApp.currentEvent?.isARepeat == true) } : nil,
                           bottomInset: pane.waitsInset)
                              .accessibilityLabel("Write in \(other.title)")
                              .onDisappear {
                                  companionFlush.flushes[other.id]?()
                                  companionFlush.flushes.removeValue(forKey: other.id)
                              }),
                          // Its own screenshots, kept with this conversation (same thumbnails as the main one).
                          thumbnails: AnyView(ForEach(other.draftAttachments) { item in AttachmentPreview(attachment: item, remove: { store.removeAttachment(item.id, from: other.id) }).equatable() }),
                          controls: AnyView(RoomPaneControls(store: store, room: other.id, flush: { companionFlush.flushes[other.id]?() }, ui: pane, sendResting: { sendFromCompanion(other.id) })),
                          boxFooter: AnyView(EmptyView()),
                          resizeGrip: AnyView(ResizeGrip().offset(x: 6).gesture(siloResizeGesture).accessibilityLabel("Resize chat column")))
    }
    /// Closes one column. Its room and draft stay where they are (the sidebar still has the
    /// room); a room with replies in flight keeps working. The other columns keep their places.
    private func closeColumn(_ id: UUID) {
        guard id != store.conversation.id else { closeSilo(); return }
        companionFlush.flushes[id]?()
        guard let next = SiloNavigator.closingColumn(deck, id: id, current: store.conversation.id) else { return }
        deck = next; savedDeck = SiloNavigator.encode(deck)
        roomUI.keep(Set(deck.openIDs).union([store.conversation.id]))
    }
    /// Holds the second writing space's pending-text flush (not view state).
    final class CompanionFlush {
        var flushes: [UUID: () -> Void] = [:]
        func flush() { for pending in Array(flushes.values) { pending() } }
    }
    @State private var companionFlush = CompanionFlush()
    /// Send from the second column: keep its words, move typing there, then send
    /// (waiting briefly if that conversation's team is still reconnecting).
    private func sendFromCompanion(_ id: UUID) {
        companionFlush.flush()
        if OpenRouterSeat.owns(store.savedConversation(id)?.focusedAgent) { store.sendOpenRouter(in: id); return }
        guard store.canOpenOtherRooms else { store.status = "Your draft is saved. Send it when the current reply finishes."; return }
        switchToSilo(id)
        guard store.conversation.id == id else { return }
        Task { @MainActor in
            for _ in 0..<40 where !store.canSend && store.conversation.id == id { try? await Task.sleep(for: .milliseconds(250)) }
            if store.conversation.id == id && store.canSend { store.send() }
        }
    }
    /// The live pane whose composer is being typed in, if any (Esc then belongs to that room).
    private func focusedPaneRoom() -> UUID? {
        guard store.livePanes, let id = ComposerFocus.focusedRoom(in: NSApp.keyWindow), store.paneRooms.contains(id) else { return nil }
        return id
    }
    private func activateCompanion(_ id: UUID) {
        guard store.canOpenOtherRooms, store.conversation.id != id else { return }
        switchToSilo(id)
    }
    private func switchToSilo(_ id: UUID) {
        companionFlush.flush()
        guard store.selectConversation(id) else { store.status = store.roomSwitchNotice ?? "Finish or stop the current reply before switching rooms."; return }
        SiloNavigator.commit(&deck, to: id, switched: true); savedDeck = SiloNavigator.encode(deck)
    }
    private var siloResizeGesture: some Gesture {
        // Global space: the edge moves while dragging, so local translation would jitter.
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                if siloDragStart == nil { siloDragStart = Double(SiloLayout.clampedRoomWidth(CGFloat(roomPreferredWidth))) }
                roomPreferredWidth = Double(SiloLayout.clampedRoomWidth(CGFloat(siloDragStart ?? roomPreferredWidth) + value.translation.width))
            }
            .onEnded { _ in siloDragStart = nil }
    }
    private func conversationColumn() -> some View {
        VStack(spacing: 0) {
            conversationHeader
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { conversationHeaderHeight = $0 }
            if let error = store.storageError { Label(error, systemImage: "externaldrive.badge.exclamationmark").foregroundStyle(.orange).font(.callout).textSelection(.enabled).padding() }
            GeometryReader { geometry in
                let rooms = openSiloConversations
                let paneIDs = rooms.map(\.id).filter { $0 != store.conversation.id }
                let count = max(1, rooms.count)
                // Jason's chosen room width, with or without Workbench beside it (as with Alexandria and Future).
                let columnWidth = SiloLayout.roomWidth(available: geometry.size.width, columns: count, preferred: CGFloat(roomPreferredWidth))
                let _ = AgentTestWorkbench.recording ? (AgentTestWorkbench.roomWidth = columnWidth, AgentTestWorkbench.roomArea = geometry.size.width, AgentTestWorkbench.roomColumns = count) : ((), (), ())
                ScrollViewReader { scroller in
                    ScrollView(.horizontal) {
                        HStack(spacing: SiloLayout.outerMargin) {
                            ForEach(rooms) { room in
                                (room.id == store.conversation.id ? openSilo(width: columnWidth) : companionSilo(room, width: columnWidth)).id(room.id)
                            }
                        }
                        .frame(height: max(0, geometry.size.height - SiloLayout.outerMargin * 2 - 12))
                        .padding(SiloLayout.outerMargin)
                    }
                    .onAppear { scroller.scrollTo(store.conversation.id, anchor: .center) }
                    // Rooms beside the open one are live panes (Staging setting); the store
                    // keeps each one's own session while it is shown.
                    .onChange(of: paneIDs + [store.conversation.id], initial: true) { _, _ in store.showPanes(paneIDs) }
                    .onChange(of: store.livePanes) { _, _ in store.showPanes(paneIDs) }
                    .onChange(of: store.conversation.id) { _, id in scroller.scrollTo(id, anchor: .center) }
                    // Workbench's Send: the destination room's column fully in view and its
                    // composer focused. Its column may only join the deck in this same update,
                    // so this waits a turn for it to be laid out.
                    .onChange(of: workbench.composerReveal) { _, reveal in revealComposer(reveal, scroller) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            .overlay(alignment: .topTrailing) { siteResults.padding(.top, 6).padding(.trailing, 24) }
        }.background {
            if reduceTransparency { SilkwireTheme.canvas }
            else { LinearGradient(stops: [.init(color: SilkwireTheme.canvasGlowLeading, location: 0), .init(color: SilkwireTheme.canvas, location: 0.18), .init(color: SilkwireTheme.canvas, location: 0.82), .init(color: SilkwireTheme.canvasGlowTrailing, location: 1)], startPoint: .leading, endPoint: .trailing) }
        }
    }
    private func revealComposer(_ reveal: ComposerReveal?, _ scroller: ScrollViewProxy) {
        guard let reveal else { return }
        DispatchQueue.main.async {
            scroller.scrollTo(reveal.room, anchor: .center)
            if reveal.focus && reveal.room == store.conversation.id { composerFocusRequest = UUID() }
        }
    }
    /// A teammate's ••• (Beta 16): person actions only, one wording. "Teammate settings…" opens
    /// their page in Settings › Teammates; the connection controls (Stop previous reply,
    /// Disconnect, Reconnect) act on the open room, so they're offered only where it applies.
    /// Room commands stay on the room; the one-on-one opens from a click on the name; this room's
    /// Team settings stay on the composer's Team button.
    @ViewBuilder private func teammateActions(_ agent: String, close: @escaping () -> Void, openRoomHere: Bool) -> some View {
        Button("Teammate settings…") { close(); SettingsNavigation.shared.teammate = agent; store.connectionsPresented = true }
        if openRoomHere, !OpenRouterSeat.owns(agent), store.roomParticipants.contains(agent) {
            let seat = store.seats[agent] ?? Seat()
            if seat.state == "needsStop" {
                Button("Stop previous reply") { close(); store.stopPrevious(agent) }.disabled(store.busy || store.connecting)
            } else if seat.state == "connected" && !seat.active {
                Button("Disconnect \(names[agent] ?? agent)") { close(); store.disconnectAgent(agent) }.disabled(!store.canChangeConversation)
            } else if seat.state == "disconnected" {
                Button("Reconnect \(names[agent] ?? agent)") { close(); store.retryTeammate(agent, in: store.conversation.id) }.disabled(store.connecting || store.storageError != nil)
            }
        }
    }
    /// A click on a teammate's name with no one-on-one showing in this card: opens their room in this
    /// card's Project (an archived one there comes back), or makes it there. Never another Project's
    /// room. Never sends anything. A click that can't open it
    /// right now says why, in the room.
    private func openOneOnOneFromSidebar(_ agent: String, project: UUID) {
        typingRoom = nil
        let offer = store.oneOnOneOffer(for: agent, in: project) // this card's Project only, as the click
        guard offer.enabled else { store.refuseRoomOpen(offer.help); return }
        if store.openOneOnOne(with: agent, in: project) { composerFocusRequest = UUID() }
        else if store.roomSwitchNotice == nil { store.status = "Couldn't open \(names[agent] ?? agent)'s one-on-one. Nothing was sent." }
    }
    private var aboutFacts: BuildFacts { BuildFacts.current(environment: store.environment) }
    private var aboutSheet: some View {
        let facts = aboutFacts
        return AboutSilkwireView(facts: facts, people: ReleaseTeam.bundled(), copyright: BundledNotices.bundledCopyright(), icon: BuildFacts.appIcon(),
                                 copy: { _ = FeedbackClipboard.write(facts) },
                                 openWebsite: { BuildLinks.open(BuildLinks.website) },
                                 openSource: { BuildLinks.open(BuildLinks.source) },
                                 openNotices: { aboutChrome.about = false; aboutChrome.notices = true })
    }
    private var feedbackSheet: some View {
        let facts = aboutFacts
        return FeedbackSheet(facts: facts, write: { _ = FeedbackClipboard.write(facts) }, openPage: { BuildLinks.open(BuildLinks.feedback) })
    }
    private var conversationHeader: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                RoomHeaderLeading(betaFeedback: BuildFacts.current(environment: store.environment).offersHeaderFeedback,
                                  trustedStaging: store.trustedStagingAvailable,
                                  openFeedback: { aboutChrome.feedback = true },
                                  openStaging: { editingProject = store.activeProject })
                // No room status here (Rooms round, Nov 21): the header spans every column, so
                // "Conversation opened…" and the like read as if they were about all of them.
                // Each room's activity shows in its own column (RoomStatusNote, reply details).
                if let prompt = AppearanceFollow.shared.terminalPrompt {
                    TerminalGreeting(prompt: prompt)
                } else {
                    Spacer(minLength: 8)
                }
                // Fix 2 (Dec 4): no pin here. A Project's brief opens from its "···" in the sidebar.
                if let back = returnConversation, back != store.conversation.id {
                    Button { if store.selectConversation(back) { returnConversation = nil } } label: { Label("Back", systemImage: "arrow.uturn.backward") }
                        .buttonStyle(.borderless).font(.system(size: 11)).help("Back to where I was").disabled(!store.canOpenOtherRooms)
                }
                // The teammate circles that sat here were removed (Jason, Nov 21): the sidebar and
                // each room's To: line already show who is in the room.
                siteSearchField
                // Fix 2 (Dec 4): no "…⌄" menu here. Rename, Archive, Export Markdown and Delete are on the
                // room itself: right-click it in the sidebar. Its "Install in Staging…" entry is gone
                // (Jason, Dec 3 addendum); the installer behind it is unchanged.
            }.frame(minHeight: SiloLayout.headerRowHeight)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { headerRowBottom = $0 }
            if showFind { searchBar }
        }.padding(.horizontal, 24).padding(.vertical, SiloLayout.headerVerticalPadding)
        .background {
            // Static scan lines stay behind the toolbar, away from prose and images.
            if AppearanceFollow.shared.darkPalette.dark.glow > 0 && !reduceTransparency && contrast != .increased {
                Canvas { context, size in
                    var lines = Path()
                    for y in stride(from: CGFloat.zero, to: size.height, by: 3) {
                        lines.addRect(CGRect(x: 0, y: y, width: size.width, height: 1))
                    }
                    context.fill(lines, with: .color(SilkwireTheme.accent.opacity(0.035)))
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottom) { Rectangle().fill(SilkwireTheme.line).frame(height: 1) }
    }
    // Site-wide search: a permanent field in the bar beneath the title bar.
    private var siteSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(store.environment.staging ? "Search rooms, Alexandria, and Forge…" : "Search rooms and Alexandria…", text: $siteQuery).textFieldStyle(.plain).focused($siteFocused)
                .onSubmit { openFirstSiteResult() }.onExitCommand { closeSiteSearch() }
                .accessibilityLabel(store.environment.staging ? "Search rooms, Alexandria, and Forge" : "Search rooms and Alexandria")
            if !siteQuery.isEmpty { Button { siteQuery = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless).accessibilityLabel("Clear search") }
        }
        .font(.system(size: 12)).padding(.horizontal, 10).padding(.vertical, 6)
        .frame(minWidth: 170, idealWidth: 280, maxWidth: 300)
        .background(SilkwireTheme.fieldFill(0.035), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(siteFocused ? SilkwireTheme.accent.opacity(0.9) : SilkwireTheme.line))
        .onChange(of: siteFocused) { _, focused in if focused { showSiteResults = true } else if siteTrimmed.isEmpty { showSiteResults = false } }
        .onChange(of: siteQuery) { _, _ in showSiteResults = true }
        .background(Button("") { siteFocused = true; showSiteResults = true }.keyboardShortcut("f", modifiers: .command).opacity(0).accessibilityHidden(true))
        .help(store.environment.staging ? "Search rooms, Alexandria, and Forge · ⌘F" : "Search every room and Alexandria · ⌘F")
    }
    @ViewBuilder private var siteResults: some View {
        if showSiteResults && (siteFocused || !siteTrimmed.isEmpty) {
            SiteSearchResults(query: siteQuery,
                              currentMatches: siteTrimmed.isEmpty ? 0 : SearchHit.find(in: store.conversation.messages, query: siteTrimmed).count,
                              conversations: Alexandria.conversations(store.conversations, query: siteTrimmed, excluding: store.conversation.id),
                              clock: transcriptClock,
                              pages: Alexandria.search(store.libraryPages, query: siteTrimmed),
                              cards: workbenchTitleMatches, searchesWorkbench: store.environment.staging,
                              pick: { siteQuery = $0; siteFocused = true },
                              openCurrent: { openCurrentMatches() },
                              openConversation: { openConversationResult($0) },
                              openPage: { openPageResult($0) },
                              openCard: { openWorkbenchResult($0) },
                              close: { closeSiteSearch() })
                .onAppear {
                    if AgentTestWorkbench.recording { AgentTestWorkbench.events.append("site search appeared") }
                }
        }
    }
    /// "Open in room" on a Workbench decision: open its room and land on the saved message.
    private func openSavedMessage(_ link: FeatureDiscussion) {
        guard let room = store.savedConversation(link.roomID), let message = room.messages.first(where: { $0.id == link.messageID }) else {
            store.status = "That message is no longer in its room."; return
        }
        if store.conversation.id != link.roomID {
            guard store.selectConversation(link.roomID) else { store.status = store.roomSwitchNotice ?? "Finish or stop the current reply before opening another room."; return }
        }
        let line = message.text.components(separatedBy: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? message.text
        let query = line.split(whereSeparator: \.isWhitespace).prefix(6).joined(separator: " ")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            showFind = true; messageSearch = query
            try? await Task.sleep(for: .milliseconds(60))
            if let index = searchHits.firstIndex(where: { $0.messageID == link.messageID }) { hitIndex = index }
        }
    }
    private func closeSiteSearch() { siteQuery = ""; showSiteResults = false; siteFocused = false }
    private func openCurrentMatches() {
        let q = siteTrimmed; showSiteResults = false; siteFocused = false
        showFind = true; messageSearch = q; hitIndex = 0
    }
    private func openConversationResult(_ hit: ConversationSearchHit) {
        let from = store.conversation.id, q = siteTrimmed
        guard store.selectConversation(hit.conversationID) else { store.status = store.roomSwitchNotice ?? "Finish or stop the current reply before opening another room."; return }
        returnConversation = from; showSiteResults = false; siteFocused = false
        // After the switch settles (switching clears find), reveal and highlight the match: the
        // message the result showed and dated (day-dividers-1), else the room's first match.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150)); showFind = true; messageSearch = q; hitIndex = 0
            guard let target = hit.messageID else { return }
            // Find's own onChange puts the match back to the first one; choose it after that.
            try? await Task.sleep(for: .milliseconds(60))
            if store.conversation.id == hit.conversationID, messageSearch == q, let index = searchHits.firstIndex(where: { $0.messageID == target }) { hitIndex = index }
        }
    }
    private func openPageResult(_ hit: LibraryHit) {
        showSiteResults = false; siteFocused = false
        withAnimation(.easeOut(duration: 0.18)) { library.show(page: hit.pageID, highlight: siteTrimmed) }
    }
    private var workbenchTitleMatches: [FeatureItem] {
        guard store.environment.staging, workbench.projectID == store.conversation.projectID,
              let board = workbench.board else { return [] }
        return FeaturesService.exactTitleMatches(siteTrimmed, in: board)
    }
    private func openWorkbenchResult(_ item: FeatureItem) {
        guard workbenchTitleMatches.contains(where: { $0.id == item.id }) else { return }
        closeSiteSearch()
        workbench.returnFocus = item.id
        workbench.openCard = item.id
        library.setDrawer(.workbench, open: true)
    }
    private func openFirstSiteResult() {
        let q = siteTrimmed; guard !q.isEmpty else { return }
        let cards = workbenchTitleMatches
        if let card = cards.first {
            if cards.count == 1 { openWorkbenchResult(card) }
            return
        }
        if !SearchHit.find(in: store.conversation.messages, query: q).isEmpty { openCurrentMatches() }
        else if let first = Alexandria.conversations(store.conversations, query: q, excluding: store.conversation.id).first { openConversationResult(first) }
        else if let page = Alexandria.search(store.libraryPages, query: q).first { openPageResult(page) }
    }
    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
            TextField("Find in this room…", text: Binding(get: { messageSearch }, set: { messageSearch = $0 })).focused($findFocused).textFieldStyle(.plain).accessibilityLabel("Find in this room").onExitCommand { messageSearch = ""; showFind = false; composerFocusRequest = UUID() }
            if !messageSearch.isEmpty {
                Text(searchHits.isEmpty ? "0 matches" : "\(hitIndex + 1) of \(searchHits.count)").font(.caption).monospacedDigit()
                // When the match being shown was said (day-dividers-1): "Yesterday, 11:50 PM".
                if let at = currentHit.flatMap({ hit in roomMessages.first { $0.id == hit.messageID }?.createdAt }) {
                    Text(TranscriptTime.dated(at, transcriptClock)).font(.caption).monospacedDigit().lineLimit(1).fixedSize()
                        .help(TranscriptTime.full(at, transcriptClock)).accessibilityLabel("Match from " + TranscriptTime.full(at, transcriptClock))
                }
                Button { moveHit(-1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.borderless).help("Previous match").accessibilityLabel("Previous match").disabled(searchHits.isEmpty)
                Button { moveHit(1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.borderless).help("Next match").accessibilityLabel("Next match").disabled(searchHits.isEmpty)
            }
            Button { messageSearch = ""; showFind = false; composerFocusRequest = UUID() } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless).help("Close find").accessibilityLabel("Close find")
        }.font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 11).padding(.vertical, 8)
        .background(SilkwireTheme.fieldFill(0.035), in: RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(findFocused ? SilkwireTheme.accent.opacity(0.9) : SilkwireTheme.line))
    }
    private var recipientPills: ForEach<[String], String, RoomRecipientChip> {
        ForEach(store.recipientPills, id: \.self) { agent in
            RoomRecipientChip(agent: agent, selected: store.targets.contains(agent),
                              status: RoomTeammateStatus.of(agent, messages: store.conversation.messages, working: store.isWorking(agent)), working: store.isWorking(agent), stopping: store.stoppingAgents.contains(agent),
                              stoppable: store.canStopTeammate(agent), disabled: store.conversation.archived,
                              disconnected: store.openRoomState.disconnected.contains(agent), reconnecting: store.openRoomState.reconnecting.contains(agent),
                              reconnect: { [store] in store.retryTeammate(agent, in: store.conversation.id) },
                              toggle: { store.toggleRecipient(agent) }, stop: { store.stopTeammate(agent) })
        }
    }
    /// What only the room being written in shows above its chips: this Mac's tasks,
    /// background jobs, and other rooms working out of sight.
    @ViewBuilder private var openStrips: some View {
        if let web = store.webAccess { WebFenceStrip(center: web) }
        if let center = store.computer { ComputerTaskStrip(center: center, conversationID: store.conversation.id.uuidString.lowercased(), room: store.conversation) }
        BackgroundJobStrip(store: store)
        ForEach(store.backgroundRoomActivities) { other in
            BackgroundRoomStrip(activity: other, reduceMotion: store.preferences.reduceMotion, open: { switchToSilo(other.id) }, stop: { store.stopBackgroundRoom(other.id) })
        }
    }
    @ViewBuilder private var openNotices: some View {
        if store.conversation.archived {
            // Search can open an archived conversation (Jason hit this): say plainly that
            // it is read-only, and offer the two ways out instead of a silently locked composer.
            HStack(spacing: 10) {
                Label("You're viewing an archived room. It's read-only.", systemImage: "archivebox").font(.callout)
                Spacer(minLength: 8)
                if let back = returnConversation, back != store.conversation.id {
                    Button("Back") { if store.selectConversation(back) { returnConversation = nil } }.disabled(!store.canChangeConversation)
                }
                Button("Restore to continue") { _ = store.archiveConversation(store.conversation.id, archived: false) }.buttonStyle(.borderedProminent).filledControl().controlSize(.small)
            }
            .padding(10).background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
    }
    private var openField: some View {
        NativeComposer(text: $store.conversation.draft, enabled: store.storageError == nil && !store.conversation.archived, textCompletion: store.preferences.textCompletion, automaticCorrection: store.preferences.automaticCorrection, returnSends: store.preferences.returnSends, focusRequest: composerFocusRequest, addURLs: { store.addAttachments($0) }, addImage: { image in
            do { try store.addAttachment(Attachment.fromImage(image)) } catch { store.status = error.localizedDescription }
        }, send: { typingRoom = nil; store.send() }, owner: store.conversation.id,
           commitDraft: { [weak store] text, id in store?.setDraft(text, for: id) },
           onTyping: { [weak store] in store?.lastKeystroke = Date(); if typingRoom != nil { typingRoom = nil } },
           registerFlush: { [weak store] flush in store?.composerFlush = flush },
           onActivate: { if typingRoom != nil { typingRoom = nil } }, bottomInset: ui.waitsInset).onChange(of: store.conversation.draft) { _, _ in store.scheduleSave() }
    }
    private var openThumbnails: some View {
        ForEach(store.conversation.draftAttachments) { item in AttachmentPreview(attachment: item, remove: { store.removeAttachment(item.id) }).equatable() }
    }
    /// The row inside the writing box, for the room being written in: the same row every
    /// column draws (RoomControlsRow), acting on the open room.
    private var openControls: some View {
        let hasInput = !store.conversation.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.conversation.draftAttachments.isEmpty
        return RoomControlsRow(state: store.openRoomState, hasInput: hasInput,
                               waitsLine: store.roomCapacityNotice,
                               statusNote: RoomStatusNote.note(status: store.status, busy: store.busy, connecting: store.connecting, needsConnection: store.openRoomState.needsConnection, notice: store.roomSwitchNotice),
                               longMessage: store.inputCharacterCount > 24000, storageBlocked: store.storageError != nil, sendReady: store.canSubmit,
                               showTeam: Binding(get: { showTeamSettings }, set: { showTeamSettings = $0; if $0 { showOptions = false; showContext = false } }),
                               teamPanel: { AnyView(TeamSettingsPanel(store: store, selected: Binding(get: { teamSettingsAgent }, set: { teamSettingsAgent = $0 }), close: { showTeamSettings = false; composerFocusRequest = UUID() })) },
                               attach: { browseAttachments() },
                               emoji: { ComposerFocus.showEmoji(for: store.conversation.id) },
                               info: { showContext.toggle(); showOptions = false },
                               connect: { store.connect() },
                               escape: { if let pane = focusedPaneRoom() { store.escapePressed(in: pane, isRepeat: NSApp.currentEvent?.isARepeat == true) } else { store.escapePressed(isRepeat: NSApp.currentEvent?.isARepeat == true) } },
                               stop: { store.stop() }, send: { store.send() },
                               sendShortcut: store.livePanes ? nil : KeyboardShortcut(.return, modifiers: .command), longOffer: store,
                               leaveOutGrok: { store.toggleRecipient("grok") },
                               shrinkForGrok: { store.prepareGrokCopies() })
    }
    @ViewBuilder private var openQueued: some View {
        if store.hasQueued {
            HStack(spacing: 8) {
                Image(systemName: "tray.and.arrow.up").foregroundStyle(SilkwireTheme.stagingTint)
                Text("A message saved by an earlier version is waiting. Bring it back to send it.").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button("Edit") { store.unqueue() }.buttonStyle(.borderless).font(.caption).help("Bring the waiting addition back into the composer")
            }.padding(.horizontal, 12).padding(.bottom, 8)
        }
    }
    private func browseAttachments() { store.addAttachments(ComposerFocus.chooseFiles()) }
    private func label(_ state: String) -> String { ["skipped":"Skipped", "queued":"Queued", "sending":"Sending", "streaming":"Replying", "completed":"Done", "interrupted":"Stopped", "cancelled":"Not sent", "unconfirmed":"Outcome unconfirmed", "failed":"Needs attention", "sent":"Sent"][state] ?? state }
}
extension RoomScoped {
    /// Questions ↑ N: each click goes to the next open question (like Find Next), from the one
    /// last jumped to or the row being read, and outlines it briefly. Never touches the draft.
    func stepQuestion(_ offset: Int = 1) {
        // Find and the question jump never both widen the room.
        if !messageSearch.isEmpty || showFind { messageSearch = ""; showFind = false }
        // A new run of jumps starts from the normal window, never an earlier run's reach.
        if !questionNav.isActive { questionReach = nil }
        let moved = offset < 0 ? questionNav.step(offset, in: roomMessages) : questionNav.jumpNext(reading: readingAnchor, in: roomMessages)
        guard let target = moved else { return }
        pauseFollowing(.question); questionScroll = UUID()
        flashQuestion(target)
    }
    /// The brief outline on the question just jumped to; it fades on its own.
    func flashQuestion(_ id: UUID) {
        ui.questionFlashSerial += 1
        let serial = ui.questionFlashSerial
        ui.questionFlash = id
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(QuestionFlash.milliseconds))
            guard ui.questionFlashSerial == serial else { return }
            withAnimation(.easeOut(duration: 0.45)) { ui.questionFlash = nil }
        }
    }
}
/// Where a question control is in the window (top-left of the window's content), for the private
/// agent-test report only, so a test can click it as Jason does. Draws nothing.
struct QuestionControlFrame: View {
    let ui: RoomUI
    let key: String
    var body: some View {
        GeometryReader { geometry in
            Color.clear.onAppear { ui.questionControlFrames[key] = geometry.frame(in: .global) }
                .onChange(of: geometry.frame(in: .global)) { _, frame in ui.questionControlFrames[key] = frame }
                .onDisappear { ui.questionControlFrames[key] = nil }
        }
    }
}
/// One open room: its header, its conversation and its writing space. Every column is this
/// one view, whichever room it shows and wherever it sits. The room being written in and
/// the rooms beside it differ only in what they are handed: the open room's live fields, or
/// another room's own session (ConversationView.openSilo and companionSilo). Scroll
/// position, following, drawn window and open panels live in `ui`, which belongs to the
/// room, so they follow the room and never the column position.
/// The room header's word on a round in progress (Beta 16 polish): "Replying…" while replies are
/// coming in, never "0 replies"; a count only once there is one and nothing is streaming.
enum RoomHeaderRounds {
    static func label(replies: Int, streaming: Bool) -> String? {
        if streaming { return "Replying…" }
        guard replies > 0 else { return nil }
        return "\(replies) \(replies == 1 ? "reply" : "replies")"
    }
}

struct RoomColumn: View, RoomScoped {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ObservedObject var store: ConversationStore
    let conversation: Conversation
    let state: ConversationStore.RoomPaneState
    let ui: RoomUI
    /// The main room (its session is in the store's own fields).
    let isOpen: Bool
    /// The column Jason last clicked into or typed in: the one the sidebar highlights.
    let isWriting: Bool
    let width: CGFloat
    /// Reading focus is independent of the composer. A nil value selects the main room.
    var readingFocused: Bool? = nil
    var onReadFocus: (() -> Void)? = nil
    var rename: () -> Void
    /// Question controls for this room; nil shows questions read-only.
    var askActions: (Message) -> JasonAskChoices.Actions?
    var captureFeature: ((FeatureCapture) -> Void)? = nil
    /// Opens a file linked in this room in Ariadne; returns why when it can't.
    var openFileLink: ((URL, UUID) -> String?)? = nil
    var headerTrailing: AnyView
    var strips: AnyView
    var pills: ForEach<[String], String, RoomRecipientChip>
    /// This column's close button, drawn at the right end of its title bar.
    var closeControl: AnyView
    var notices: AnyView
    var field: AnyView
    /// This room's attachments, drawn inside the writing box.
    var thumbnails: AnyView
    var controls: AnyView
    var boxFooter: AnyView
    var resizeGrip: AnyView
    var composerMeasured: ((CGFloat) -> Void)? = nil
    /// Height of the writing space, chosen by dragging its top edge (remembered).
    @AppStorage("composer.fieldHeight", store: SilkwireDefaults.store) private var composerFieldHeight = Double(SiloLayout.defaultComposerHeight)
    @State private var composerDragStart: Double?
    @AppStorage("room.width.v1", store: SilkwireDefaults.store) private var roomPreferredWidth = Double(SiloLayout.defaultRoomWidth)
    @State private var roomTitleHovered = false
    /// The Mac's clock, calendar and formats for day dividers (a fixed clock in tests).
    @Environment(\.transcriptClock) private var transcriptClock
    @State private var atNewest = false
    /// The Questions button's drawn width, held for it while it fades out (FadingButtonRoom).
    @State private var questionsWidth: CGFloat = 0
    @State private var endMeasurement: TranscriptEndMeasurement?
    var roomMessages: [Message] { conversation.messages }
    /// Follows "Auto-scroll replies by default", pausing on its own when this column is scrolled up.
    /// A column that is following stays at its newest words when it changes size (the
    /// window, or another column opening and narrowing it so its text wraps taller).
    private func repinIfFollowing(_ proxy: ScrollViewProxy) {
        guard RoomScroll.repinsOnResize(following: following) else { return }
        let ticket = ui.scrollTicket
        Task { @MainActor in
            // Rows that wrap taller are laid out lazily, some well after the resize.
            for delay in RoomScroll.repinDelays {
                try? await Task.sleep(for: .milliseconds(delay))
                guard ui.isCurrentScroll(ticket) else { return }
                guard following else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }
    private var following: Bool { RoomScroll.follows(autoScroll: store.preferences.autoScrollReplies, paused: followPaused, searching: !messageSearch.isEmpty) }
    /// The blank-chat recorder's view of this column: room and column, rows it should draw
    /// against rows drawn, following and its last cause, anchors, edge and the real scroll
    /// offset. Ids, counts and positions only; built only when something is recorded.
    private var blankChatLayout: BlankChatLayout {
        let frames = rowFrames.frames, viewport = rowFrames.viewport
        let scan = BlankChatVisibility.scan(frames, viewport: viewport)
        let limit = displayLimit
        return BlankChatLayout(room: conversation.id, column: isOpen ? .open : .side, writing: isWriting, x: Double(rowFrames.columnX), width: Double(width),
                               messages: roomMessages.count, drawnLimit: limit, hidden: TranscriptWindow.hiddenCount(count: roomMessages.count, limit: limit), plan: ui.drawPlan,
                               measured: frames.count, onScreen: scan.onScreen, topRow: scan.top,
                               following: following, paused: followPaused, find: !messageSearch.isEmpty, autoScroll: store.preferences.autoScrollReplies,
                               lastChange: ui.lastFollowChange, lastUserScroll: BlankChatRecorder.userScrolled(conversation.id),
                               edge: RoomDisplayWindow.heldEdge(steppingQuestions: questionNav.isActive, pinnedToPrompt: roundPrompt != nil, reading: followPaused), questions: questionNav.isActive,
                               prompt: roundPrompt, pinned: pinnedPrompt, reading: readingAnchor, stableReading: stableReadingAnchor,
                               viewport: Double(viewport), contentEnd: transcriptEndY.map(Double.init), clip: BlankChatClip(rowFrames.probe?.enclosingScrollView), ticket: ui.scrollTicket)
    }
    private var blankChatState: String { blankChatLayout.line(now: Date()) }
    private func recordMessagesChanged(_ old: Int, _ new: Int) {
        BlankChatRecorder.note(conversation.id, "messages", "\(old)->\(new) | " + blankChatState)
        BlankChatTrace.kick(conversation.id, rowFrames, "messages")
    }
    /// Following turned on or off (RoomScroll.follows): which input changed and why, with the layout.
    private func recordFollowing(_ enabled: Bool) {
        let now = BlankChatFollowInputs(paused: followPaused, find: !messageSearch.isEmpty, autoScroll: store.preferences.autoScrollReplies)
        let why = BlankChatReport.followWhy(now, before: ui.followInputs, last: ui.lastFollowChange)
        ui.followInputs = now
        BlankChatRecorder.note(conversation.id, enabled ? "following-on" : "following-off", "why=" + why + " | " + blankChatState)
        BlankChatTrace.kick(conversation.id, rowFrames, enabled ? "following-on" : "following-off")
    }
    /// The rows this redraw lists, for the recorder (Staging only; no redraw depends on it).
    private func noteDrawPlan(window: Int, eligible: Int) {
        guard store.environment.staging else { return }
        ui.drawPlan = BlankChatDrawPlan(window: window, eligible: eligible)
    }
    @AppStorage(BehindTheScenes.key, store: SilkwireDefaults.store) private var behindTheScenes = false
    /// Pass receipts are only shown in completion details, including while using Find.
    private func showsInTranscript(_ message: Message) -> Bool {
        if message.isPassReceipt { return false }
        return behindTheScenes || !messageSearch.isEmpty || !BehindTheScenes.hides(message)
    }
    /// Edge flips and their re-seats, kept out of the transcript's modifier chain.
    private func recordEdge(_ kind: String, _ detail: Any, _ restore: Any) {
        BlankChatRecorder.note(conversation.id, kind, "\(detail) restore=\(restore) following=\(following) | " + blankChatState)
        if kind == "edge-flip" { BlankChatTrace.kick(conversation.id, rowFrames, "edge-flip") }
    }
    private func recordQuestionJump() {
        BlankChatRecorder.note(conversation.id, "question-jump", "to=" + BlankChatReport.short(questionNav.target) + " drawnLimit=\(displayLimit)")
    }
    private func recordRoomAppeared() {
        BlankChatRecorder.configure(staging: store.environment.staging, library: store.environment.library)
        BlankChatRecorder.note(conversation.id, "room-appeared", "messages=\(roomMessages.count) drawnLimit=\(displayLimit)")
        ui.followInputs = BlankChatFollowInputs(paused: followPaused, find: !messageSearch.isEmpty, autoScroll: store.preferences.autoScrollReplies)
    }
    /// Changes when this room's newest words change, and only then. The store-wide transcript
    /// revision also counted every word of every other room, so the open room glided on another
    /// room's reply (typing-smooth); each column now follows its own room's words only.
    private var replyRevision: UInt64 { RoomScroll.signal(roomMessages) }
    /// Questions polish: every question is drawn on its own message (no held card at rest).
    private func display(_ message: Message) -> Message { ui.displayed(message) }
    /// One column for every room (openrouter-citizens): an OpenRouter one-on-one is the same
    /// bordered room with the same header as everyone else's.
    var body: some View { standardColumn }
    private var standardColumn: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(SilkwireTheme.line).frame(height: 1)
            // Drawn only when something it draws from changed (RoomTranscriptHost): a reply in
            // another room, typing, a timer or a store change elsewhere leaves it as it is.
            RoomTranscriptHost(column: self, inputs: transcriptInputs).equatable().frame(maxWidth: .infinity, maxHeight: .infinity)
                // Sidebar build: a plain click in these messages moves the cursor to this room's
                // typing box (TypeToRoom). The probe draws nothing and takes no clicks.
                .background(TypeToRoomProbe(room: conversation.id))
                .simultaneousGesture(TapGesture().onEnded { onReadFocus?() })
            Rectangle().fill(SilkwireTheme.line).frame(height: 1)
            composer.fixedSize(horizontal: false, vertical: true)
                .background {
                    GeometryReader { measured in
                        Color.clear.onChange(of: measured.size.height, initial: true) { _, height in
                            if height.isFinite && height >= 0 { composerMeasured?(height) }
                        }
                    }
                }
        }
        .frame(width: width)
        .background(SilkwireTheme.columnFill)
        .clipShape(RoundedRectangle(cornerRadius: SiloLayout.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SiloLayout.cornerRadius, style: .continuous)
                .strokeBorder(SilkwireTheme.line, lineWidth: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // Drag the column's right edge to make chat wider or narrower, within limits.
        .overlay(alignment: .trailing) { resizeGrip }
        .accessibilityElement(children: .contain).accessibilityLabel("Room: \(conversation.title)")
    }
    private var header: some View {
        let faces = state.targets.compactMap { names[$0] }.sorted()
        let unread = ReadMarks.unreadCount(roomMessages)
        let asks = JasonAsks.openCount(roomMessages)
        return HStack(spacing: 8) {
            Button(action: rename) {
                HStack(spacing: 6) {
                    Text(conversation.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        .foregroundStyle(ReadMarks.roomTint(conversation))
                        .shadow(color: ReadMarks.roomTint(conversation).opacity(reduceTransparency || contrast == .increased ? 0 : AppearanceFollow.shared.darkPalette.dark.glow), radius: 5)
                    Image(systemName: "pencil").font(.caption2).foregroundStyle(.secondary).opacity(roomTitleHovered ? 1 : 0)
                }
            }.buttonStyle(.plain).onHover { roomTitleHovered = $0 }.help("Rename room").accessibilityLabel("Rename \(conversation.title)").disabled(store.storageError != nil)
            // "To:" so the faces read as recipients, not as who is working (Nov 19, Codex).
            if !faces.isEmpty { Text("To:").font(.caption).foregroundStyle(.secondary) }
            HStack(spacing: -5) { ForEach(faces, id: \.self) { InitialCircle(name: $0, size: 20) } }
                .help(faces.isEmpty ? "No one selected" : "Your next message goes to " + faces.joined(separator: ", "))
                .accessibilityElement().accessibilityLabel(faces.isEmpty ? "No one selected" : "Writing to " + faces.joined(separator: ", "))
            // An OpenRouter one-on-one names the exact model and what the teammate can do.
            if let router = OpenRouterSeats.seat(conversation.focusedAgent) { OpenRouterHeaderBadge(seat: router) }
            Spacer(minLength: 8)
            if let rounds = conversation.rounds, rounds.talking,
               let words = RoomHeaderRounds.label(replies: rounds.replies, streaming: !state.working.isEmpty || roomMessages.suffix(8).contains { $0.state == "streaming" }) {
                Text(words).font(.caption2).foregroundStyle(.secondary)
            }
            // Questions polish: no purple badge here; Questions ↑ N sits beside Latest ↓.
            if unread > 0 {
                UnreadCountBadge(count: unread)
                Button("Mark all read") { store.markAllRead(in: conversation.id) }.buttonStyle(.borderless).font(.system(size: 10))
            }
            if RoomReplySummary.showsCompleted(status: state.status, openAsks: asks), let summary = RoomReplySummary(conversation: conversation) {
                RoomReplyDetails(summary: summary).font(.caption2).id(conversation.rounds?.messageID ?? conversation.id.uuidString)
            }
            headerTrailing
            // Close sits at the top right of every column (Jason, Nov 13); its 30-point target
            // overhangs the bar's padding so the bar keeps its height.
            closeControl.padding(.vertical, -8).padding(.trailing, -8)
        }.padding(.horizontal, 16).padding(.vertical, 10)
    }
    private var composerResizeGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                if composerDragStart == nil { composerDragStart = composerFieldHeight }
                // Dragging the top edge upward makes the writing space taller.
                composerFieldHeight = Double(SiloLayout.clampedComposer(CGFloat(composerDragStart ?? composerFieldHeight) - value.translation.height))
            }
            .onEnded { _ in composerDragStart = nil }
    }
    /// Recipient chips and the room's settings button, directly above the writing box.
    private var chips: some View {
        PillFlowLayout(spacing: 6) {
            pills
            Button { showOptions.toggle(); showContext = false } label: { Image(systemName: "ellipsis.circle") }
                .buttonStyle(.borderless).help("Room options").accessibilityLabel("Room options for \(conversation.title)").accessibilityIdentifier("room.column.settings")
        }
    }
    /// Closing room settings (× or Esc) puts the keyboard back in this room's writing box. The
    /// draft is not touched (Polish 1).
    private func closeOptions() { showOptions = false; composerFocusRequest = UUID() }
    private var optionsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                // The width in effect: a room saved at the old Narrow (460) reads as today's Narrow,
                // not as a Custom width it can't have.
                let shown = Double(SiloLayout.clampedRoomWidth(CGFloat(roomPreferredWidth)))
                let presets = [SiloLayout.narrowRoomWidth, SiloLayout.mediumRoomWidth, SiloLayout.wideRoomWidth].map(Double.init)
                Picker("Room width", selection: Binding(get: { shown }, set: { roomPreferredWidth = $0 })) {
                    Text("Narrow").tag(presets[0])
                    Text("Medium").tag(presets[1])
                    Text("Wide").tag(presets[2])
                    if !presets.contains(shown) {
                        Text("Custom (\(Int(shown)) pt)").tag(shown)
                    }
                }
                .pickerStyle(.menu).fixedSize()
                .help("Applies to open rooms. You can also drag a room's right edge. A narrower window shows fewer rooms at once; it never changes this width.")
                Spacer(minLength: 8)
                // Top-right, larger and higher contrast, with a real click target (Polish 1).
                PanelCloseButton(label: "Close room options") { closeOptions() }.padding(.top, -4).padding(.trailing, -4)
            }
            Toggle("Auto-scroll replies", isOn: Binding(get: { store.preferences.autoScrollReplies }, set: { store.setAutoScroll($0); if $0 { resume(.autoScrollOn) } })).toggleStyle(.checkbox)
            Toggle("Start new replies at my message", isOn: Binding(get: { store.preferences.startRepliesAtPrompt }, set: { store.setStartRepliesAtPrompt($0); if !$0 { pinnedPrompt = nil } })).toggleStyle(.checkbox)
                .disabled(!store.preferences.autoScrollReplies)
                .help("After you press Send, keep your message at the top so long replies start on screen instead of below the fold.")
            Toggle("Open floor: nobody needs a turn to talk", isOn: Binding(get: { store.preferences.openFloor }, set: { store.setOpenFloor($0) })).toggleStyle(.checkbox)
            Toggle("Read first: teammates see earlier replies before writing", isOn: Binding(get: { store.preferences.readFirst }, set: { store.setReadFirst($0) })).toggleStyle(.checkbox).disabled(!store.preferences.openFloor).padding(.leading, 18)
                .help("Teammates answer one after another and add only what's new, so you read less. A teammate who takes longer than 90 seconds doesn't hold up the next one. Turn off for separate opinions from everyone at once.")
            ConversationRoundsSettings(store: store, room: conversation.id)
            Button { showOptions = false; showContext = true } label: { Label("Context & folders", systemImage: "info.circle") }.buttonStyle(.borderless)
        }.font(.callout).padding(12).frame(maxWidth: .infinity, alignment: .leading).background(SilkwireTheme.surface, in: RoundedRectangle(cornerRadius: 10))
        // Esc closes it wherever the keyboard is in this window (the drawers' rule), newest panel first.
        .background(PanelEscape(panel: "room-options") { event in PanelKeys.handle(event, panel: "room-options", close: closeOptions) })
    }
    /// The writing space. Everything that comes and goes (task strips, held questions, who
    /// is replying, open panels, notices) sits above the chips, so the chips and the row of
    /// controls keep their places through typing, sending, focus changes and new replies.
    private var composer: some View {
        // Tighter above the composer (Jason, Nov 15); who is replying now sits at the bottom of the chat.
        VStack(spacing: 5) {
            strips
            ConversationRoundsStatus(store: store, room: isOpen ? nil : conversation.id)
            if showOptions { optionsPanel }
            if showContext { contextDetails }
            if state.targets.isEmpty && state.answering == nil && !OpenRouterSeat.owns(conversation.focusedAgent) { Text("A saved recipient is no longer in this Project. Choose who should receive this message.").font(.caption).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading) }
            notices
            // Questions polish: an answer clicked while the draft had words waits here, apart from it.
            if let chip = store.questionClicks.chip(for: conversation.id),
               conversation.messages.contains(where: { $0.id == chip.ask && $0.ask?.isOpen == true }) {
                let room = conversation.id
                AnswerChipView(chip: chip, sending: store.answerRequest(for: chip.ask) != nil, send: { [store] in store.sendAnswerChip(room: room) }, cancel: { [store] in store.cancelAnswerChip(room: room) })
            }
            HStack(alignment: .center, spacing: 8) {
                chips
                Spacer(minLength: 0)
            }
            VStack(spacing: 0) {
                if let author = state.answering {
                    let room = conversation.id
                    DraftAnswerNotice(author: author, problem: state.answerProblem, choices: state.answerChoices,
                                      choose: { [store] agent in store.sendAnswer(to: agent, in: room) }).padding(.horizontal, 12).padding(.top, 8)
                }
                // While this room waits for capacity, a writing space dragged very small is
                // shown tall enough for the whole notice and a line of the draft.
                let composerFieldHeight = RoomCapacityNotice.fieldHeight(saved: CGFloat(self.composerFieldHeight), notice: state.waits == nil ? 0 : ui.waitsInset)
                field.frame(height: CGFloat(composerFieldHeight))
                    // Drag the top edge to make the writing space taller or shorter (Jason); remembered.
                    .overlay(alignment: .top) {
                        HeightGrip().offset(y: -6).gesture(composerResizeGesture).accessibilityLabel("Resize writing space")
                    }
                    // The capacity notice lies over the bottom of the writing space, just above
                    // Send; the text is inset by its height (RoomCapacityNotice).
                    .overlay(alignment: .bottom) {
                        if let waits = state.waits {
                            RoomCapacityNotice(waitsLine: waits, side: !isOpen)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { ui.waitsInset = $0 }
                        }
                    }
                    .onChange(of: state.waits == nil) { _, gone in if gone { ui.waitsInset = 0 } }
                // Attachments sit inside the composer's border as small thumbnails (Jason),
                // so the composer reads as one object and never grows a second row outside it.
                if !conversation.draftAttachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) { thumbnails }
                            .padding(.horizontal, 12).padding(.top, 8)
                    }
                }
                controls.padding(.horizontal, 12).padding(.bottom, 9).padding(.top, 4)
                boxFooter
            }.background(SilkwireTheme.fieldFill(0.025), in: RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(SilkwireTheme.line))
        }.padding(.horizontal, 22).padding(.vertical, 10).background(SilkwireTheme.well(0.15)).overlay(alignment: .top) { Rectangle().fill(SilkwireTheme.line).frame(height: 1) }
        // No save on recipient change here: toggleRecipient already saves, and saving
        // again whenever a silo switch changes the recipient wrote the whole workspace twice.
    }
    private var contextDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("Room context").font(.headline); Spacer(); Button { showContext = false } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Close context details") }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    // Revisions, tasks and the supplied-history note are read from the session of
                    // the room being written in; a room beside it shows what is saved with it.
                    if isOpen {
                        if !AppEdition.isBeta { RevisionStatusView(store: store) }
                        WorkspaceTasksView(store: store)
                        Text(store.contextDisclosure).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Text("Last supplied per agent").font(.subheadline.weight(.medium))
                    ForEach(state.pills, id: \.self) { agent in
                        VStack(alignment: .leading, spacing: 3) {
                            if let snapshot = conversation.historyContext?[agent] {
                                Text("\(names[agent] ?? agent): \(snapshot.supplied) of \(snapshot.total) history messages" + (snapshot.shortened ? " · shortened" : ""))
                                if let components = snapshot.components, let total = snapshot.promptCharacters {
                                    Text("Prompt: \(total) / \(ContextBudget.promptCap(for: agent).formatted()) characters").font(.caption)
                                    ForEach(components.keys.sorted(), id: \.self) { key in
                                        Text("\(contextComponentName(key)): \(components[key] ?? 0)").font(.caption2).foregroundStyle(.secondary)
                                    }
                                    if let bytes = snapshot.imageAttachmentBytes, bytes > 0 { Text("Images: \(bytes) bytes, supplied separately").font(.caption2) }
                                }
                                Text(snapshot.recordedAt, format: .dateTime.month().day().hour().minute()).font(.caption2).foregroundStyle(.secondary)
                            } else { Text("\(names[agent] ?? agent): no recorded context count yet").foregroundStyle(.secondary) }
                        }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text("Counts cover shared history supplied at that agent’s last dispatch, not its total memory or tokens. Replies earlier in the same team turn can make counts differ. Project brief and current message are supplied separately.").font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("Permission diagnostics") {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(state.pills, id: \.self) { agent in
                                if let snapshot = conversation.historyContext?[agent], let hash = snapshot.capabilityHash {
                                    Text("\(names[agent] ?? agent): snapshot \(hash.prefix(12)) · \(snapshot.folderCount ?? 0) folders").font(.caption2).textSelection(.enabled)
                                }
                            }
                            Text("Identifies the capability instructions sent with the last acknowledged dispatch. This does not prove the model used them or that a file operation ran.").font(.caption2).foregroundStyle(.secondary)
                        }.padding(.top, 5)
                    }.font(.caption)
                    Divider()
                    let folders = store.projects.first { $0.id == conversation.projectID }?.connectedFolders ?? []
                    Text(folders.isEmpty ? "No Project folders connected" : "\(folders.count) shared Project \(folders.count == 1 ? "folder" : "folders") · read-only").font(.subheadline.weight(.medium))
                    ForEach(folders) { folder in Text(folder.name).font(.callout).foregroundStyle(.secondary) }
                    Text("Builder editing and execution require a separate grant and an explicitly started task.").font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 230)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(SilkwireTheme.surface, in: RoundedRectangle(cornerRadius: 10))
    }
    /// How many rows the room draws: the normal window, reaching back to the
    /// question being stepped to or the current Find match, and no further.
    private var displayLimit: Int {
        let reach = messageSearch.isEmpty ? (questionNav.isActive ? questionReach : ui.linkReach) : currentHit?.messageID
        return RoomDisplayWindow.limit(base: shownLimit, items: roomMessages, reaching: reach)
    }
    /// The Find match or question being shown: the row the drawn rows are placed around.
    private func transcriptFocus(in all: [Message]) -> Int? {
        let id = messageSearch.isEmpty ? (questionNav.isActive ? questionReach : ui.linkReach) : currentHit?.messageID
        return id.flatMap { id in all.firstIndex { $0.id == id } }
    }
    /// The drawn rows are bounded while Jason reads further up, or a match or question is shown;
    /// while following, the room draws its normal window of the newest messages.
    private func drawnRows(_ all: [Message], limit: Int) -> TranscriptSpan.Drawn {
        let focus = transcriptFocus(in: all)
        return ui.drawnRows(all, start: all.count - min(limit, all.count), anchor: focus ?? readingIndex(in: all), focus: focus != nil, cut: followPaused || focus != nil)
    }
    /// How many rows the window reaches back over, arrivals not handled yet (RoomUI.drawnLimit) and a
    /// reply still being written (RoomUI.writingLimit) included.
    private func windowLimit(_ all: [Message]) -> Int {
        let agentNames = TeammateAuthors.all
        return ui.writingLimit(ui.drawnLimit(displayLimit, all, paused: followPaused), all, paused: followPaused) {
            $0.state == "streaming" && agentNames.contains($0.author) &&
                ($0.workspaceNotice != nil || !TranscriptFlow.isHeld($0.author, state: $0.state, agentNames: agentNames, text: $0.text))
        }
    }
    /// windowLimit at the start of a redraw: a reply that took its place since the last one is noticed
    /// here, while the old layout is still measured (ReplyPlace).
    private func placedLimit(_ all: [Message]) -> Int {
        ui.keepPlace(all, following: following)
        return windowLimit(all)
    }
    /// Every measured layout, scrolling included: the drawn rows slide toward the reader.
    private func slideRows() {
        let all = roomMessages
        let limit = windowLimit(all)
        let start = all.count - min(limit, all.count)
        switch ui.slideSpan(all, start: start, width: width, cut: followPaused || transcriptFocus(in: all) != nil) {
        case .hideReleased(let first):
            // The column changed width: the released rows' heights no longer hold. They wait above
            // the window instead (Show earlier), and the resize re-seat keeps the reader in place.
            BlankChatRecorder.note(conversation.id, "span-released-hidden", "start=\(start)->\(first)")
            shownLimit = all.count - first
        case .changed: BlankChatRecorder.note(conversation.id, "span-slide", ui.span.report)
        case .none: break
        }
    }
    /// Show earlier: released rows above come back first (as scrolling to them would); otherwise
    /// the window reaches 25 rows further back and the room keeps the row that was first in view.
    private func showEarlier(_ drawn: TranscriptSpan.Drawn, firstID: UUID?, _ proxy: ScrollViewProxy) {
        // Choosing older messages is reading: the room holds its top edge and draws only the rows
        // near him (TranscriptSpan), as when he scrolls back himself.
        pauseFollowing(.showEarlier)
        if ui.restoreReleasedBlock() { return }
        let all = roomMessages
        shownLimit = TranscriptWindow.earlier(limit: all.count - drawn.hiddenAbove, count: all.count)
        ui.showFromWindowStart(keeping: firstID)
        let ticket = ui.scrollTicket
        if let firstID { Task { @MainActor in try? await Task.sleep(for: .milliseconds(40)); guard ui.isCurrentScroll(ticket) else { return }; proxy.scrollTo(firstID, anchor: .top) } }
    }
    /// Back to recent (and Latest): the question bar closes, Find clears and the room
    /// draws its normal window again at the newest words. History is kept; only the
    /// display shrinks.
    private func returnToRecent(_ proxy: ScrollViewProxy, _ button: RecentButton) {
        BlankChatRecorder.note(conversation.id, "back-to-recent", "by=" + button.rawValue)
        messageSearch = ""; questionNav.end(); questionJumpSerial += 1; shownLimit = RoomDisplayWindow.normal; ui.linkReach = nil; ui.linkTarget = nil; ui.resetSpan()
        pinnedPrompt = nil; resume(.latest); newReplies = false
        scrollToLatest(proxy)
    }
    /// Following comes back on only through one of Jason's own ways back (ScrollIntent);
    /// each is recorded with its reason and the room's new scroll ticket.
    private func resume(_ reason: ScrollIntent.Resume) {
        // RoomUI logs the resume, its cause and the new ticket (follow-resumed / follow-resume-kept).
        resumeFollowing(reason)
    }
    /// A held change's review opened or was left (HeldReviewScroll). Opening pauses following
    /// and brings the review's first line to the top of the view; leaving one whose top had
    /// scrolled away keeps its reply in view. Every move checks the scroll ticket first.
    private func landReview(_ request: HeldReviewScroll.Request, _ proxy: ScrollViewProxy) {
        switch request.event {
        case .opened(let item):
            ui.noteReview("open handled")
            ui.reviewMessages[item] = request.message
            pauseFollowing(.review); ui.reads(request.message); edgeRestoreSerial += 1
            let ticket = ui.scrollTicket
            ui.reviewLandingTicket = ticket
            BlankChatRecorder.note(conversation.id, "review-open", "ticket=\(ticket)")
            Task { @MainActor in
                for delay in HeldReviewScroll.landingDelays {
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard ui.isCurrentScroll(ticket), ui.reviewRequest?.serial == request.serial else { break }
                    var still = Transaction(); still.disablesAnimations = true
                    withTransaction(still) { proxy.scrollTo(HeldReviewScroll.anchor(item), anchor: .top) }
                }
                if ui.reviewLandingTicket == ticket { ui.reviewLandingTicket = nil }
            }
        case .left(_, let top):
            ui.noteReview("left handled paused=\(followPaused) top=\(top.map { String(format: "%.0f", Double($0)) } ?? "-")")
            guard followPaused, HeldReviewScroll.keepsReplyInView(panelTop: top) else { return }
            let ticket = ui.scrollTicket
            BlankChatRecorder.note(conversation.id, "review-left", "ticket=\(ticket)")
            Task { @MainActor in
                for delay in HeldReviewScroll.leaveDelays {
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard ui.isCurrentScroll(ticket), ui.reviewRequest?.serial == request.serial else { ui.noteReview("left move stood down ticket=\(ui.scrollTicket) was \(ticket)"); return }
                    // The later checks move only if the reply is still not on screen: a long reply that
                    // just shrank can leave the lazy rows' first estimate pointing at a reply below it.
                    let checking = delay > HeldReviewScroll.leaveDelays[1]
                    if checking, HeldReviewScroll.replyOnScreen(ui.rowFrames.frames[request.message], viewport: ui.rowFrames.viewport) { ui.noteReview("left landed by \(delay)ms"); return }
                    ui.noteReview("left move \(delay)ms" + (checking ? " (reply top)" : ""))
                    var still = Transaction(); still.disablesAnimations = true
                    withTransaction(still) {
                        if checking {
                            // Still not on screen: the lazy rows can keep a reply's old, taller height
                            // for a while after it shrinks, so anything measured from its end lands too
                            // low. Its top does not depend on its height.
                            proxy.scrollTo(request.message, anchor: .top)
                        } else {
                            // The reply's end first (its list is gone after its last item), then the end of its held list.
                            proxy.scrollTo(request.message, anchor: .bottom)
                            proxy.scrollTo(HeldReviewScroll.listEndAnchor(request.message), anchor: UnitPoint(x: 0, y: HeldReviewScroll.listEndLanding))
                        }
                    }
                }
            }
        }
    }
    /// Replies arrived below while Jason reads a reply with an open review: hold that row where it
    /// sat on screen while the lazy rows re-lay out (a tall review row was otherwise moved off
    /// screen). Jason's own scrolling, Send or Latest (a new ticket) stops it.
    private func holdReviewRow(_ place: ReadingPlace, _ proxy: ScrollViewProxy) {
        let ticket = ui.scrollTicket
        BlankChatRecorder.note(conversation.id, "review-hold", "ticket=\(ticket)")
        Task { @MainActor in
            for delay in HeldReviewScroll.arrivalHoldDelays {
                try? await Task.sleep(for: .milliseconds(delay))
                guard ui.isCurrentScroll(ticket), followPaused else { return }
                var still = Transaction(); still.disablesAnimations = true
                withTransaction(still) { reseat(place, proxy) }
            }
        }
    }
    /// Scrolls `place`'s row back to where it sat on screen (falls back to its top edge).
    private func reseat(_ place: ReadingPlace, _ proxy: ScrollViewProxy) {
        let y = place.anchorY(rowHeight: rowFrames.frames[place.id]?.height, viewport: rowFrames.viewport)
        proxy.scrollTo(place.id, anchor: y.map { UnitPoint(x: 0, y: $0) } ?? .top)
    }
    /// Takes one step of a question jump. False when the question has left the room.
    /// Lands on one message from a link: the same steps as a question jump (widen to reach it,
    /// then center it as rows settle), outlined until Jason goes back to recent. Jason's own
    /// scrolling, a newer jump or the room leaving the screen stops it.
    private func landOnLinkedMessage(_ id: UUID, _ proxy: ScrollViewProxy) {
        let all = roomMessages
        guard let index = all.firstIndex(where: { $0.id == id }) else { ui.refuseLink(RoomLinkClick.cantShow("it’s no longer in this room’s history.")); return }
        if let hidden = RoomLinkClick.hiddenReason(all[index]) { ui.refuseLink(RoomLinkClick.cantShow(hidden)); return }
        messageSearch = ""; showFind = false
        if questionNav.isActive { questionNav.end() }
        edgeRestoreSerial += 1
        pauseFollowing(.find)
        let widening = RoomDisplayWindow.needsWidening(targetIndex: index, count: all.count, limit: displayLimit)
        questionJumpSerial += 1
        let serial = questionJumpSerial, room = conversation.id, ticket = ui.scrollTicket
        ui.linkTarget = id; ui.reads(id)
        Task { @MainActor in
            var jump = QuestionJump(ticket: .init(serial: serial, room: room, question: id), widening: widening)
            @MainActor func onScreen() -> Bool { rowFrames.frames[id].map { $0.height > 1 && $0.maxY > 0 && $0.minY < rowFrames.viewport } ?? false }
            // Another jump, Latest or another room has taken over: that is where Jason went instead.
            @MainActor func current() -> Bool { serial == questionJumpSerial && ui.onScreenRoom(room) == room && ui.linkTarget == id }
            // His own scroll stops the jump, and the link says so unless he is already there.
            @MainActor func mayMove() -> Bool {
                if ui.isCurrentScroll(ticket) { return true }
                if current(), !onScreen() { ui.refuseLink(RoomLinkClick.cantShow("you scrolled before it got there. Click the link again.")) }
                return false
            }
            while let delay = jump.nextDelay {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard mayMove(), let action = jump.fire(stillCurrent: current()) else { return }
                switch action {
                case .toDrawnTop: proxy.scrollTo("top", anchor: .top)
                case .widen: ui.linkReach = id; ui.focusNavigated()
                case .land: proxy.scrollTo(id, anchor: .center)
                }
            }
            // A busy Mac can take longer to lay the older rows out.
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(250))
                guard current(), !onScreen() else { return }
                guard mayMove() else { return }
                proxy.scrollTo(id, anchor: .center)
            }
            if current(), !onScreen() { ui.refuseLink(RoomLinkClick.cantShow("the room couldn’t draw it. Click the link again.")) }
        }
    }
    private func performQuestionJump(_ action: QuestionJump.Action, to id: UUID, _ proxy: ScrollViewProxy) -> Bool {
        BlankChatRecorder.note(conversation.id, "jump-step", "\(action) to=" + BlankChatReport.short(id))
        switch action {
        case .toDrawnTop: proxy.scrollTo("top", anchor: .top)
        case .widen: questionReach = id; ui.focusNavigated()
        case .land:
            let all = roomMessages
            guard let index = all.firstIndex(where: { $0.id == id }) else { return false }
            switch RoomDisplayWindow.jumpLanding(targetIndex: index, count: all.count, limit: displayLimit) {
            case .roomTop:
                // The oldest drawn row: show the room's top (Show earlier, then the question).
                if TranscriptWindow.hiddenCount(count: all.count, limit: displayLimit) > 0 { proxy.scrollTo("top", anchor: .top) }
                else { proxy.scrollTo(id, anchor: .top) }
            case .center: proxy.scrollTo(id, anchor: .center)
            }
        }
        return true
    }
    /// Find closed. The room shrinks back to normal; it stays on the row being read
    /// when that row is still drawn, otherwise it goes to the newest words.
    private func findEnded(_ proxy: ScrollViewProxy) {
        // The row read while Find was open; readingAnchor was already re-measured after the
        // shrink. Taken first, so a room switch or question step also clears it.
        let tracked = findReading.take(fallback: readingAnchor)
        // Stepping to a question or Latest already decided where the room goes.
        guard !questionNav.isActive, followPaused else { return }
        let all = roomMessages
        let reading = tracked.flatMap { id in all.firstIndex { $0.id == id } }
        shownLimit = RoomDisplayWindow.normal; ui.linkReach = nil; ui.linkTarget = nil; ui.resetSpan()
        switch RoomDisplayWindow.landing(readingIndex: reading, count: all.count) {
        case .stay:
            let ticket = ui.scrollTicket
            if let anchor = tracked { Task { @MainActor in try? await Task.sleep(for: .milliseconds(40)); guard ui.isCurrentScroll(ticket) else { return }; proxy.scrollTo(anchor, anchor: .top) } }
        case .latest:
            pinnedPrompt = nil; resume(.findClosed); newReplies = false
            scrollToLatest(proxy)
        }
    }
    /// Go to the end now, and again once the (smaller) window has been laid out.
    private func scrollToLatest(_ proxy: ScrollViewProxy) {
        withAnimation(store.preferences.reduceMotion ? nil : .easeOut(duration: 0.3)) { proxy.scrollTo("bottom", anchor: .bottom) }
        let ticket = ui.scrollTicket
        Task { @MainActor in
            for delay in [40, 160] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard ui.isCurrentScroll(ticket), !followPaused, messageSearch.isEmpty else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }
    /// Jumping to the bottom in the same moment new rows appear can leave the lazy
    /// list unpainted (blank until the next scroll). Jump now, then again once the
    /// new rows have been laid out, so the conversation always shows.
    private func followBottom(_ proxy: ScrollViewProxy) {
        BlankChatRecorder.note(conversation.id, "follow-bottom")
        scrollToFollowTarget(proxy)
        let ticket = ui.scrollTicket
        Task { @MainActor in
            for delay in [40, 160] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard ui.isCurrentScroll(ticket), following, messageSearch.isEmpty else { return }
                scrollToFollowTarget(proxy)
            }
        }
    }
    /// While following: hold your just-sent message at the top (so long replies start on
    /// screen), otherwise keep the newest text in view as before.
    private func scrollToFollowTarget(_ proxy: ScrollViewProxy) {
        proxy.scrollTo("bottom", anchor: .bottom)
    }
    /// Auto-scroll as a gentle glide: a few nudges a second, each easing toward the newest
    /// words, so arriving text drifts up instead of flying. Scrolling up stops it.
    private func glideToLatest(_ proxy: ScrollViewProxy) {
        guard following, !followGlide else { return }
        followGlide = true
        let ticket = ui.scrollTicket
        Task { @MainActor in
            // Pinned like Messages (Jason, Nov 14): no timer and no easing. Changes in the same
            // moment coalesce into one jump-free pin, so the newest line never forms below the edge.
            await Task.yield()
            followGlide = false
            guard ui.isCurrentScroll(ticket), following else { return }
            var pin = Transaction(); pin.disablesAnimations = true
            withTransaction(pin) { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }
    /// Where the row being read sits in the room's history (nil when unknown or gone).
    private func readingIndex(in all: [Message]) -> Int? {
        guard let id = ui.hold?.row ?? readingPlace?.id ?? readingAnchor else { return nil }
        return all.firstIndex { $0.id == id }
    }
    /// Where "Last read" points: the start of the replies to Jason's latest message
    /// (his prompt). -1 = it's above the window, +1 = below, nil = on screen or none.
    private func lastReadDirection() -> Int? {
        guard !atNewest, messageSearch.isEmpty, let target = roundPrompt else { return nil }
        if let frame = rowFrames.frames[target], frame.maxY > 0, frame.minY < rowFrames.viewport { return nil }
        let all = roomMessages
        guard let targetIndex = all.firstIndex(where: { $0.id == target }), let anchor = readingAnchor,
              let anchorIndex = all.firstIndex(where: { $0.id == anchor }), anchorIndex != targetIndex else { return nil }
        return anchorIndex > targetIndex ? -1 : 1
    }
    /// One transcript row (the same view, modifiers and id for every drawn message).
    /// `day`: the day this row opens, drawn as its divider just above it, inside the row's measured
    /// frame, so the drawn-row window (TranscriptSpan) keeps the divider's height with the row's.
    @ViewBuilder private func transcriptRow(_ message: Message, hit: SearchHit?, highlightedQuestion: UUID?, day: Date? = nil) -> some View {
        // Every closure a row keeps names the room by its ID and the message by its ID or text. A
        // closure that used `conversation` or `store` directly captured this whole column, the room's
        // full message list included, and a row kept the list as it was when it was first drawn
        // (blank-cache-2: 981 copies after 1,000 arrivals, held through the rows' hover responders).
        let room = conversation.id, project = conversation.projectID, id = message.id, text = message.text
        // Share (Polish 3): a finished reply or the user's own message, with words to share.
        let author = SetupModel.shared.label(for: message.author)
        let shareable = !text.isEmpty && message.author != "Builder" && (message.state == "completed" || message.author == ReplyScroll.userAuthor)
        let retryAgent = ["failed", "unconfirmed"].contains(message.state) ? RoomFollowUps.agent(named: message.author) : nil
        let canRetry = retryAgent.map { store.hasDisconnectedSeat($0, in: room) && (isOpen || store.paneRooms.contains(room)) } == true
        // An OpenRouter one-on-one: the person's undelivered message keeps its explicit Retry.
        let routerRetry: (() -> Void)? = conversation.openRouterRetryMessageID(for: message).map { retryID in
            { [store] in store.sendOpenRouter(in: room, retrying: retryID) }
        }
        let streamingAgent = message.state == "streaming" ? TeammateAuthors.agent(for: message.author) : nil
        let stalled = streamingAgent.map { agent in
            StalledReplyActions(name: names[agent] ?? agent, accountSignedIn: store.accountMarker(agent) == .signedIn,
                                stop: { [store] in store.stopTeammate(agent, in: room) },
                                openTeam: { [ui] in ui.teamSettingsAgent = agent; DispatchQueue.main.async { ui.showTeamSettings = true } })
        }
        let paused = (isOpen || store.paneRooms.contains(room)) ? store.backgroundJobChoices(for: message, in: room) : []
        let shown: Message = {
            var shown = display(message).withJobActivity(conversation.backgroundJobs ?? [])
            if let task = paused.first, message.detail == BackgroundJobText.limitDetail {
                shown.text = BackgroundJobText.pauseLine(task.title)
            }
            return shown
        }()
        let _ = ui.opensDay(id, day != nil)
        VStack(spacing: 10) {
        if let day { TranscriptDayDivider(day: day) }
        TranscriptMessageRow(message: shown, query: messageSearch, selectedHit: hit, seat: isOpen && message.state == "streaming" ? names.first(where: { $0.value == message.author }).flatMap { store.seats[$0.key] } : nil, reduceMotion: store.preferences.reduceMotion, canStop: isOpen && store.canStopBuilderMessage(message), stop: { [store, message] in store.stopBuilderMessage(message) }, retry: canRetry ? { [store] in
            if let retryAgent { store.retryTeammate(retryAgent, in: room) }
        } : nil, problemAction: message.sendProblem == nil ? nil : store.sendProblemAction(message, in: room), problemDisabled: message.sendProblem != nil && store.sendProblemDisabled(message, in: room), resolveProblem: message.sendProblem == nil ? nil : { [store] in store.resolveSendProblem(id, $0, in: room) }, retryDisabled: state.busy || state.connecting || store.storageError != nil, retryAttempt: isOpen && message.author == "Builder" ? { [store, message] in store.retryAttempt(message, room: room) } : nil, toggleRead: { [store] in store.toggleRead(id, in: room) }, revealFile: { [store] in store.revealComposerFile($0, room: room, project: project) }, askActions: askActions(message), click: message.ask?.isOpen == true ? store.questionClicks.pending[id] : nil, pendingAnswer: message.ask?.isOpen == true ? JasonAsks.pendingAnswer(for: message, requestID: store.answerRequest(for: message.id), in: roomMessages) : nil, share: shareable ? MessageShareContext(room: room, message: id, author: author, at: message.createdAt, destinations: { [store] in store.shareDestinations(from: room) }, share: { [store] destination, piece in MessageShareAction.run(store, destination, piece) }, roomTitle: { [store] in store.savedConversation(room)?.title ?? "" }) : nil, heldActions: HeldMemoryActions(save: { [store] in store.saveHeldMemory(room: room, messageID: id, item: $0, reviewed: $1) }, discard: { [store] in store.discardHeldMemory(room: room, messageID: id, item: $0) }, review: { [store] in store.heldMemoryReview(room: room, messageID: id, item: $0) }, scroll: { [ui] in ui.requestReview($0, message: id) }, reviewTop: { [ui] in ui.reviewFrames[$0]?.minY }, book: ui.heldReviews), stalled: stalled,
                             missedReady: Set((message.missedHandoffs ?? []).map(\.seat).filter { store.canSendMissedHandoff(room: room, message: id, seat: $0) }),
                             sendMissed: (message.missedHandoffs ?? []).isEmpty ? nil : { [store] seat in store.sendMissedHandoff(room: room, message: id, seat: seat) },
                             pausedJobs: paused, continueJob: paused.isEmpty ? nil : { [store] job in store.continueBackgroundJob(job, in: room) },
                             retryJob: (isOpen || store.paneRooms.contains(room)) ? store.retryableBackgroundJob(for: message, in: room).map { [store] job in { store.retryBackgroundJob(job, in: room) } } : nil,
                             openRouterRetry: routerRetry,
                             openRouterRetryDisabled: store.openRouterTurns[room] != nil,
                             openLink: { [weak store, weak ui, openFileLink] url in
                                 guard let store else { return .discarded }
                                 return RoomLinkClick.open(url, store: store, from: room, message: id, ui: ui, openFile: { openFileLink?($0, room) ?? (openFileLink == nil ? "Files can't be opened from here." : nil) })
                             }).equatable().frame(maxWidth: 820)
            .contextMenu {
                // Moved here from the card's hover row (Polish 3): a finished teammate reply only.
                if message.state == "completed", !text.isEmpty, let seat = TeammateAuthors.agent(for: message.author), agents.contains(seat) {
                    Button("Send to Builder…") { [store] in store.prepareBuilder(text) }.disabled(!(isOpen && store.canChangeConversation))
                }
                if store.environment.staging, let project, let captureFeature,
                   ["sent", "completed"].contains(message.state), !message.isPassReceipt, !text.isEmpty {
                    Button("Save to Forge…") {
                        captureFeature(.init(projectID: project, roomID: room, messageID: id, text: limitedUTF16(text, to: 8000)))
                    }
                }
                // grok-latency-2: this reply's timing record (event names and times), Staging only.
                // Nothing is read until it is chosen.
                if store.environment.staging, let request = message.requestId, GrokSeat.authorAliases.contains(message.author),
                   !["queued", "sent", "sending"].contains(message.state) {
                    Button("Copy timing for this reply") { Task { await GrokTurnLog.copyToPasteboard(requestID: request) } }
                }
            }
            .overlay { if message.id == highlightedQuestion || message.id == ui.linkTarget { RoundedRectangle(cornerRadius: 10).strokeBorder(SilkwireTheme.accent, lineWidth: 2).padding(-5).allowsHitTesting(false).accessibilityHidden(true) } }
            .overlay(alignment: .topLeading) {
                if let notice = ui.linkNotice, notice.message == id { RoomLinkNoticeView(notice: notice) { [ui] in ui.closeLinkNotice() }.offset(x: 14, y: notice.y + 14) }
            }
            if isOpen, message.author == "Builder", message.state == "workspacePaused", let workspace = message.requestId {
                Button("Continue") { store.continueWorkspace(workspace) }
                    .disabled(state.busy || state.connecting || store.storageError != nil)
            }
        }
            .zIndex(ui.linkNotice?.message == id ? 1 : 0)
            .frame(maxWidth: .infinity).id(message.id)
            .background(transcriptFrame(message.id))
    }
    private func transcriptFrame(_ id: UUID) -> some View {
        GeometryReader { geometry in
            Color.clear.preference(key: TranscriptFrames.self, value: [id: geometry.frame(in: .named("transcript-viewport"))])
        }
    }
    private var isReadingFocused: Bool { readingFocused ?? isOpen }
    private func updateReadPosition(end: TranscriptEndMeasurement?, viewport: CGFloat) {
        let visible = RoomScroll.newestIsVisible(contentEnd: end?.y, viewport: viewport,
                                                drawsNewest: end?.drawsNewest == true, searching: !messageSearch.isEmpty)
        if atNewest != visible { atNewest = visible }
        let reading = isReadingFocused
        if visible, end?.content == RoomScroll.signal(roomMessages), reading, NSApplication.shared.isActive {
            store.replyBecameVisible(in: conversation.id, newest: roomMessages.last?.id, focused: reading, appActive: true, newestVisible: visible)
        }
    }
    /// Everything the transcript and its rows read from outside this room's own view state
    /// (RoomUI, which Observation tracks by itself), as values (RoomTranscriptHost).
    private var transcriptInputs: TranscriptInputs {
        let all = roomMessages, room = conversation.id
        // Only rows that show them read these, so only those rows' teammates are looked up.
        var problems: [UUID: String] = [:]
        var streaming = Set<String>(), retrying = Set<String>(), asks: [UUID: String] = [:], stoppable = Set<UUID>(), clicks: [UUID: QuestionClicks.Pending] = [:]
        for message in all {
            if message.state == "streaming", let agent = TeammateAuthors.agent(for: message.author) { streaming.insert(agent) }
            if isOpen, message.author == "Builder", ["sending", "streaming"].contains(message.state), store.canStopBuilderMessage(message) { stoppable.insert(message.id) }
            if ["failed", "unconfirmed"].contains(message.state), let agent = RoomFollowUps.agent(named: message.author) { retrying.insert(agent) }
            if message.sendProblem != nil { problems[message.id] = "\(store.sendProblemAction(message, in: room).map { String(describing: $0) } ?? "none") \(store.sendProblemDisabled(message, in: room))" }
            if message.ask?.isOpen == true, let request = store.answerRequest(for: message.id) { asks[message.id] = request }
            if message.ask?.isOpen == true, let click = store.questionClicks.pending[message.id] { clicks[message.id] = click }
        }
        return TranscriptInputs(room: room, messages: all, jump: store.messageJump.flatMap { $0.room == room ? $0.serial : nil } ?? 0, heldAsks: conversation.rounds?.heldAsks, isOpen: isOpen, isWriting: isWriting, width: width, readingFocused: isReadingFocused, ui: ObjectIdentifier(ui),
                                busy: state.busy, connecting: state.connecting, stopping: state.stopping,
                                autoScroll: store.preferences.autoScrollReplies, startAtPrompt: store.preferences.startRepliesAtPrompt, reduceMotion: store.preferences.reduceMotion,
                                behindTheScenes: behindTheScenes, canChange: isOpen && store.canChangeConversation, storageError: store.storageError != nil,
                                shownBeside: store.paneRooms.contains(room), livePanes: store.livePanes,
                                seats: isOpen ? streaming.sorted().map { agent in store.seats[agent].map { [agent, $0.state, $0.activity, $0.lastEventAt.map { "\($0.timeIntervalSinceReferenceDate)" } ?? ""] } ?? [agent] } : [],
                                signedIn: streaming.sorted().map { store.accountMarker($0) == .signedIn },
                                retryable: retrying.sorted().filter { store.hasDisconnectedSeat($0, in: room) }, pendingAnswers: asks, stoppable: stoppable, clicks: clicks, problems: problems)
    }
    fileprivate var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if roomMessages.isEmpty { VStack(spacing: 15) {
                        SilkwireSpider().fill(SilkwireTheme.accent.opacity(0.7)).frame(width: 55, height: 55)
                        Text("A place to think together").font(.title3.weight(.medium))
                        // First-day tidy: a one-on-one never talks about a team.
                        let solo = conversation.focusedAgent.flatMap { names[$0] }
                        Text(solo.map { "Say hello to \($0). This conversation is just the two of you." } ?? "Message your Project’s team, or choose one participant below.").font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity).padding(.vertical, 80) }
                    // Computed once per redraw (not once per row), and only the newest
                    // messages are drawn. A question jump or Find match widens the window
                    // back to that message only; Back to recent shrinks it again.
                    let hit = currentHit
                    let all = roomMessages
                    // While Jason reads, replies that arrived but are not handled yet are drawn below
                    // the same first row, as the arrival handler is about to keep it (RoomUI.drawnLimit).
                    let limit = placedLimit(all)
                    // While Jason reads, only the rows near him are drawn, and they slide with him
                    // (TranscriptSpan): released rows above stand in as one block of their height.
                    let drawn = drawnRows(all, limit: limit)
                    let highlightedQuestion = ui.questionFlash.flatMap { id in all.contains { $0.id == id && $0.ask?.isOpen == true } ? id : nil }
                    let shown = all[drawn.range]
                    // Also trims the display cache to exactly the drawn rows (RoomUI.keepDisplayed).
                    let _ = ui.drewWindow(shown)
                    let hidden = drawn.hiddenAbove
                    if hidden > 0 {
                        Button { showEarlier(drawn, firstID: shown.first?.id, proxy) } label: { Label("Show \(min(hidden, TranscriptWindow.step)) earlier messages", systemImage: "arrow.up") }
                        .buttonStyle(.bordered).help("Older messages stay saved on this Mac. They're only drawn when you ask, which keeps typing smooth.")
                        .typeToRoomKeepsClick()
                        .frame(maxWidth: .infinity).id("top")
                    }
                    if drawn.spacer > 0 { Color.clear.frame(height: drawn.spacer).accessibilityHidden(true) }
                    // No empty reserved cards: a teammate's card appears once its first words
                    // arrive. Until then they're named once in the quiet "thinking…" line.
                    let agentNames = TeammateAuthors.all
                    // Every reply shows from its first words, whoever else is writing: what the room
                    // draws is what is saved. (Until Beta 16 one teammate had the floor at a time and
                    // any reply after theirs was held back, finished or not. A teammate who had shown
                    // a line before a tool kept an early place, so when they started again a reply
                    // already on the page vanished.)
                    let ready = shown.filter { message in
                        guard showsInTranscript(message) else { return false }
                        // A host refusal can be the first visible part of a reply.
                        return message.workspaceNotice != nil || ["failed", "unconfirmed"].contains(message.state) ||
                            !TranscriptFlow.isHeld(message.author, state: message.state, agentNames: agentNames, text: message.text)
                    }
                    let _ = noteDrawPlan(window: shown.count, eligible: ready.count)
                    // Every drawn row is laid out in full, so its real height is always known. A lazy
                    // stack estimated the height of every row it had not laid out; in long rooms of tall
                    // replies those estimates were thousands of points wrong and changed as rows came
                    // and went, leaving the view where the stack had laid out no row (the blank chat) or
                    // a scroll aimed at the wrong row (blank-fix-1). Drawing in full is affordable because
                    // the drawn rows are bounded wherever Jason reads (TranscriptSpan, windowed-1).
                    // Rows keep the saved order: a reply takes its place when its first words arrive
                    // (TranscriptFlow.placeFirstWords).
                    let order = Array(ready)
                    // One divider per local calendar day (day-dividers-1): above the first shown message of
                    // each day, from the stored times only. Rows keep their order; nothing is rewritten.
                    let calendar = transcriptClock.calendar
                    let days = TranscriptDays.placements(drawn: order, drawnIDs: Set(shown.lazy.map(\.id)),
                                                         openers: TranscriptDays.openers(all, calendar: calendar, shows: showsInTranscript), calendar: calendar)
                    ForEach(order) { message in transcriptRow(message, hit: hit, highlightedQuestion: highlightedQuestion, day: days[message.id]) }
                    if drawn.newer > 0 { TranscriptNewerBelow(count: drawn.newer) }
                    // Who is thinking is shown once, in the strip under the chat. A line here
                    // appeared and vanished with every turn and pushed the bubbles around.

                    // Landing strip: fixed empty space under the last bubble, tall enough to clear
                    // the Last read / Latest buttons, so text forms above them between glide nudges
                    // (Jason, Nov 14). Fixed height, so it adds no jitter of its own.
                    Color.clear.frame(height: TranscriptFlow.landingStrip).id("bottom")
                        .background(GeometryReader { geometry in
                            Color.clear.preference(key: TranscriptEndY.self, value: TranscriptEndMeasurement(
                                y: geometry.frame(in: .named("transcript-viewport")).minY,
                                drawsNewest: drawn.newer == 0 && !order.isEmpty,
                                content: RoomScroll.signal(all)))
                        })
                }.padding(.horizontal, 24).padding(.top, 14).padding(.bottom, 18)
                .onGeometryChange(for: CGFloat.self) { geometry in
                    let words = geometry.frame(in: .named("transcript-viewport"))
                    return words.height < (geometry.bounds(of: .named("transcript-viewport"))?.height ?? 0) ? max(0, words.minY) : 0
                } action: { ui.contentTop = $0 }
                .padding(.top, ui.shortRoomLead)
                .frame(minHeight: ui.heldHeight, alignment: .top)
                .background { transcriptFrame(TranscriptFrameBox.content) }
                .background(alignment: .topLeading) { TranscriptScrollHandle(box: rowFrames).frame(width: 1, height: 1).allowsHitTesting(false).accessibilityHidden(true) }
                // Staging only: lets the blank-chat recorder read this scroll view's real offset.
                .background(alignment: .topLeading) { if store.environment.staging { BlankChatScrollProbe(box: rowFrames).allowsHitTesting(false).accessibilityHidden(true) } }
                // Leaving or switching this room stands its pending blank capture down.
                .modifier(BlankChatRoomLifecycle(room: conversation.id, appeared: {}))
            }
            .background(GeometryReader { geometry in Color.clear
                .onAppear {
                    rowFrames.viewport = geometry.size.height; rowFrames.columnX = geometry.frame(in: .global).minX
                    updateReadPosition(end: endMeasurement, viewport: geometry.size.height)
                }
                .onChange(of: geometry.size.height) { old, height in
                    rowFrames.viewport = height
                    updateReadPosition(end: endMeasurement, viewport: height)
                    BlankChatRecorder.note(conversation.id, "viewport-height", String(format: "%.0f->%.0f", Double(old), Double(height)))
                }
                // Another column opening or closing narrows or widens this one without any
                // window resize.
                .onChange(of: geometry.size.width) { _, _ in repinIfFollowing(proxy) }
                // Where this column sits, for the blank-chat recorder only (no layout reads it).
                .onChange(of: geometry.frame(in: .global).minX) { _, x in rowFrames.columnX = x } })
            .coordinateSpace(name: "transcript-viewport")
            .onPreferenceChange(TranscriptEndY.self) { end in
                let before = transcriptEndY
                let y = end?.y
                transcriptEndY = y
                endMeasurement = end
                updateReadPosition(end: end, viewport: rowFrames.viewport)
                // Scrolling back down to the very end yourself picks following up again, like
                // Messages. Layout alone (a blank frame, a reflow) putting the end on screen does not.
                // The recorder notes how far the end moved and the layout at that moment.
                if followPaused, messageSearch.isEmpty, ui.drawsNewest {
                    ui.endMeasured(contentEnd: y, viewport: rowFrames.viewport, rowsOnScreen: ReadingPlace.rowsOnScreen(rowFrames.frames, viewport: rowFrames.viewport),
                                   "contentEnd=" + (before.map { String(format: "%.0f", Double($0)) } ?? "-") + "->" + (y.map { String(format: "%.0f", Double($0)) } ?? "-") + " | " + blankChatState)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                updateReadPosition(end: endMeasurement, viewport: rowFrames.viewport)
            }
            .onChange(of: isReadingFocused) { _, _ in updateReadPosition(end: endMeasurement, viewport: rowFrames.viewport) }
            .onChange(of: store.unreadCount(for: conversation.id)) { _, _ in updateReadPosition(end: endMeasurement, viewport: rowFrames.viewport) }
            .onPreferenceChange(HeldReviewFrames.self) { frames in ui.reviewFrames = frames }
            .onPreferenceChange(HeldControlFrames.self) { frames in ui.heldControlFrames = frames }
            .onChange(of: ui.reviewRequest) { _, request in if let request { landReview(request, proxy) } }
            .onPreferenceChange(TranscriptFrames.self) { measured in
                rowFrames.measured(measured)
                let frames = rowFrames.frames
                // A reply took its place: this layout is first scrolled back to where Jason was reading.
                guard ui.settlePlace() else { return }
                slideRows()
                BlankChatRecorder.observeRows(room: conversation.id, frames: frames, viewport: rowFrames.viewport, messageCount: roomMessages.count, state: blankChatState)
                if BlankChatRecorder.enabled, !roomMessages.isEmpty, ReadingPlace.onScreenCount(frames, viewport: rowFrames.viewport) == 0 { BlankChatTrace.kick(conversation.id, rowFrames, "zero-rows") }
                // The top row actually on screen and its offset. A frame with no row on screen
                // (blank, or not laid out yet) keeps the last real place.
                let place = ReadingPlace.measure(frames, viewport: rowFrames.viewport)
                let visible = place?.id
                findReading.observe(top: visible, findOpen: !messageSearch.isEmpty)
                if let place { readingPlace = place }
                if let visible, readingAnchor != visible || stableReadingPlace != place {
                    if readingAnchor != visible { readingAnchor = visible; if isOpen { recordDiagnosticTranscriptAnchor(visible) } }
                    anchorSettlement?.cancel()
                    anchorSettlement = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(150))
                        guard !Task.isCancelled, resizeRestore == nil else { return }; stableReadingAnchor = visible; stableReadingPlace = place
                    }
                }
            }
            .background(TranscriptResizeObserver {
                BlankChatRecorder.note(conversation.id, "resize", "following=\(following)")
                repinIfFollowing(proxy)
                guard !following, let current = readingAnchor else { return }
                if resizeRestore == nil { resizeAnchor = stableReadingAnchor ?? current; resizePlace = stableReadingPlace ?? readingPlace }
                let anchor = resizeAnchor ?? current
                let place = resizePlace?.id == anchor ? resizePlace : nil
                resizeRestore?.cancel()
                let ticket = ui.scrollTicket
                resizeRestore = Task { @MainActor in
                    // Lazy variable-height rows can need a second layout after a width change.
                    // Hold the original row, at its original offset, through that reflow.
                    for delay in [50, 100, 150] {
                        try? await Task.sleep(for: .milliseconds(delay))
                        guard !Task.isCancelled, ui.isCurrentScroll(ticket), !following else { return }
                        if let place { reseat(place.reflowed(rowHeight: rowFrames.frames[place.id]?.height), proxy) } else { proxy.scrollTo(anchor, anchor: .top) }
                    }
                    resizeRestore = nil; resizeAnchor = nil; resizePlace = nil; ui.endResizeHold()
                }
            })
            .background { if isOpen { Color.clear.frame(width: 0, height: 0).transcriptDiagnosticProbe() } }
            .overlay { ScrollIntentObserver(pause: {
                // Jason scrolled back: pause, and a new ticket stands every pending move down.
                ui.userScrolledBack(); edgeRestoreSerial += 1; BlankChatRecorder.note(conversation.id, "user-scroll", "back ticket=\(ui.scrollTicket)"); BlankChatTrace.kick(conversation.id, rowFrames, "user-scroll"); resizeRestore?.cancel(); resizeRestore = nil; resizeAnchor = nil; resizePlace = nil; ui.endResizeHold()
            }, forward: {
                // Jason scrolled toward newer words. While reading this is his scroll too; if it
                // reaches the real bottom (now, or as momentum lands) following comes back on.
                guard followPaused else { return }
                ui.userScrolledForward(); edgeRestoreSerial += 1; BlankChatRecorder.note(conversation.id, "user-scroll", "forward ticket=\(ui.scrollTicket)"); BlankChatTrace.kick(conversation.id, rowFrames, "user-scroll"); resizeRestore?.cancel(); resizeRestore = nil; resizeAnchor = nil; resizePlace = nil; ui.endResizeHold()
                if messageSearch.isEmpty, ui.drawsNewest {
                    ui.endMeasured(contentEnd: transcriptEndY, viewport: rowFrames.viewport, rowsOnScreen: ReadingPlace.rowsOnScreen(rowFrames.frames, viewport: rowFrames.viewport), "on-forward-scroll | " + blankChatState)
                }
            }, pressed: { y in
                ui.pressed = (y, ProcessInfo.processInfo.systemUptime)
                ui.closeLinkNotice()
                // Jason clicked in the conversation or started selecting: he is reading here, so new
                // words never move it. Latest, Send or scrolling to the end follow again.
                if !followPaused { pauseFollowing(.reading); edgeRestoreSerial += 1 }
                ui.reads(at: y)
            }) }
            // Two quiet ways back, floating so they never shift the conversation:
            // Last read (start of the replies to your latest message) and Latest.
            // The bottom of the chat (Jason, Nov 15): who is replying, with Ari turning, on the
            // left; the ways back on the right. The landing strip holds this row's space.
            .overlay(alignment: .bottom) {
                let lastRead = lastReadDirection()
                let paused = followPaused && messageSearch.isEmpty
                // A widened room (question jump, Find, Show earlier) offers the way back.
                let widened = messageSearch.isEmpty && RoomDisplayWindow.isExpanded(limit: displayLimit, count: roomMessages.count)
                // Questions ↑ N shows while any question in this room is open, wherever it sits.
                let openQuestions = JasonAsks.openCount(roomMessages)
                HStack(spacing: 8) {
                // The buttons take their full width first; the pill gets what is left and fits itself
                // into it. It is drawn over an empty space, so it can never push, wrap or move them.
                Color.clear.frame(maxWidth: .infinity).allowsHitTesting(false).overlay(alignment: .leading) {
                    RoomReplyingLine(busy: state.busy, replying: RoomReplyingLine.replying(in: roomMessages, row: state.pills), stopping: state.stopping, reduceMotion: store.preferences.reduceMotion)
                        .animation(nil, value: openQuestions > 0)
                        .modifier(FadingButtonRoom(fading: openQuestions > 0 ? 1 : 0, gone: openQuestions == 0, width: questionsWidth + 8))
                }
                if lastRead != nil || paused || widened || openQuestions > 0 {
                    HStack(spacing: 8) {
                        if openQuestions > 0 {
                            let origin = questionNav.origin(reading: readingAnchor)
                            let arrow = QuestionNavigator.arrow(from: origin, to: QuestionNavigator.next(from: origin, in: roomMessages), in: roomMessages)
                            Button(QuestionNavigator.buttonLabel(open: openQuestions, arrow: arrow)) { stepQuestion() }
                                .buttonStyle(SoftAccentButtonStyle()).tint(SilkwireTheme.questionViolet).background(SilkwireTheme.canvas, in: Capsule()).shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                                .help(openQuestions == 1 ? "1 question is waiting for your answer. Go to it." : "\(openQuestions) questions are waiting for your answer. Go to the next one.")
                                .accessibilityLabel("\(openQuestions) open \(openQuestions == 1 ? "question" : "questions"). Go to the next one.")
                                .accessibilityIdentifier("room.questions")
                                .background(QuestionControlFrame(ui: ui, key: "questions"))
                                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { questionsWidth = $0 }
                                .transition(.opacity)
                        }
                        if let lastRead, let target = roundPrompt {
                            Button(lastRead < 0 ? "Last read ↑" : "Last read ↓") { pauseFollowing(.lastRead); ui.reads(target); withAnimation(store.preferences.reduceMotion ? nil : .easeOut(duration: 0.3)) { proxy.scrollTo(target, anchor: .top) } }
                                .buttonStyle(SoftAccentButtonStyle()).background(SilkwireTheme.canvas, in: Capsule()).shadow(color: .black.opacity(0.22), radius: 6, y: 2).help("Back to the start of the replies to your latest message")
                        }
                        if paused || widened {
                            Button(widened ? "Back to recent ↓" : "Latest ↓") { returnToRecent(proxy, .latestButton) }
                                .buttonStyle(SoftAccentButtonStyle()).background(SilkwireTheme.canvas, in: Capsule()).shadow(color: .black.opacity(0.22), radius: 6, y: 2).help(widened ? "Back to the newest words. Earlier history stays saved; the room just draws less of it." : "Jump to the newest words and keep following")
                        }
                    }
                    .lineLimit(1).fixedSize().layoutPriority(1)
                    .typeToRoomKeepsClick()
                    .transition(.opacity)
                }
                }
                .frame(height: RoomReplyingLine.height)
                // The Questions button fades out when the last open question is answered or dismissed.
                .animation(store.preferences.reduceMotion ? nil : .easeOut(duration: 0.35), value: openQuestions > 0)
                .padding(.horizontal, 24).padding(.bottom, 10)
            }
             .onChange(of: currentHit?.id) { _, _ in edgeRestoreSerial += 1; ui.focusNavigated(); if let hit = currentHit {
                ui.reads(hit.messageID)
                proxy.scrollTo(hit.messageID, anchor: .center)
                // An older match widens the window this same update; its row exists after layout.
                let ticket = ui.scrollTicket
                Task { @MainActor in try? await Task.sleep(for: .milliseconds(50)); if ui.isCurrentScroll(ticket), currentHit?.id == hit.id { proxy.scrollTo(hit.messageID, anchor: .center); proxy.scrollTo(hit.anchor, anchor: .center) } }
            } }
            // A room-message link (RoomMessageLink) asked to show one message of this room.
            .onChange(of: store.messageJump, initial: true) { _, jump in
                guard let jump, jump.room == conversation.id, ui.handledMessageJump != jump.serial else { return }
                ui.handledMessageJump = jump.serial
                landOnLinkedMessage(jump.message, proxy)
            }
            .environment(\.openURL, OpenURLAction { [store] url in
                // Sidebar build: a link click opens the link and nothing else (TypeToRoom).
                RoomLinkClick.open(url, store: store, from: conversation.id)
            })
            .onChange(of: questionScroll, initial: true) { _, _ in
                guard let id = questionNav.target else { return }
                // A newer question jump owns the view: any pending edge re-seat stands down,
                // even when the held edge stays top (Codex review, A-to-B).
                recordQuestionJump()
                edgeRestoreSerial += 1
                pauseFollowing(.question); ui.reads(id)
                // Reaching an older question: go to the top of what is drawn first, then widen
                // (widening mid-window left lazy rows above the document's top edge). Then
                // scroll once it's drawn, and once more after the rows have real heights.
                let all = roomMessages
                let widening = all.firstIndex(where: { $0.id == id }).map { RoomDisplayWindow.needsWidening(targetIndex: $0, count: all.count, limit: displayLimit) } ?? false
                questionJumpSerial += 1
                // The ticket names this column's own room: changing the room being written in
                // leaves the jump alone; the room leaving the screen stops it (RoomUI.retire).
                let ticket = QuestionJump.Ticket(serial: questionJumpSerial, room: conversation.id, question: id)
                // Jason's own scrolling (a new scroll ticket) also stops it.
                let scrollTicket = ui.scrollTicket
                Task { @MainActor in
                    var jump = QuestionJump(ticket: ticket, widening: widening)
                    while let delay = jump.nextDelay {
                        if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                        // Checked before every step, the first included: a later click, Back to
                        // recent, Send or a room switch stops this jump before it moves anything.
                        guard ui.isCurrentScroll(scrollTicket) else { return }
                        guard let action = jump.fire(stillCurrent: QuestionJump.isCurrent(ticket, latest: questionJumpSerial, room: ui.onScreenRoom(conversation.id), navigator: questionNav)) else { return }
                        guard performQuestionJump(action, to: id, proxy) else { return }
                    }
                }
            }
            // Questions polish: answering or dismissing never moves the room; the next click of
            // Questions goes on from the question last jumped to (its place in the room still counts).
            .onChange(of: recentRequest) { _, _ in returnToRecent(proxy, .questionBarBackToRecent) }
            .onChange(of: messageSearch.isEmpty) { wasEmpty, isEmpty in
                if !wasEmpty && isEmpty { findEnded(proxy) }
                updateReadPosition(end: endMeasurement, viewport: rowFrames.viewport)
            }
            .onChange(of: following) { _, enabled in if enabled { newReplies = false }; recordFollowing(enabled) }
            // Opening a conversation shows its end. After that, glideToLatest is the only
            // thing that follows new words, so nothing snaps on its own.
            // While stepping through questions the room holds its top edge, so rows below an
            // older question settling to their real heights can't push it out of view.
            // While Jason reads further up the room holds its top edge too, so a reply growing
            // below him (streaming, completing, the next teammate's turn) never moves his rows.
            .defaultScrollAnchor(RoomDisplayWindow.heldEdge(steppingQuestions: questionNav.isActive, pinnedToPrompt: roundPrompt != nil, reading: followPaused) == .top ? .top : .bottom)
            // The edge just switched: re-seat the view so it never sits on empty space (blank chat).
            .onChange(of: RoomDisplayWindow.heldEdge(steppingQuestions: questionNav.isActive, pinnedToPrompt: roundPrompt != nil, reading: followPaused)) { _, edge in
                let restore = RoomDisplayWindow.restoreAfterEdgeChange(to: edge, following: following, question: questionNav.isActive ? questionNav.target : nil, reading: stableReadingAnchor ?? readingAnchor)
                edgeRestoreSerial += 1
                let serial = edgeRestoreSerial, room = conversation.id, ticket = ui.scrollTicket
                let reseatsReading = !(questionNav.isActive && questionNav.target != nil)
                recordEdge("edge-flip", "to=\(edge)", restore)
                Task { @MainActor in
                    // Once after the new rows lay out, once more after they reach real heights.
                    for delay in [60, 160] {
                        try? await Task.sleep(for: .milliseconds(delay))
                        guard ui.isCurrentScroll(ticket), RoomDisplayWindow.edgeRestoreStillCurrent(serial: serial, latest: edgeRestoreSerial, room: room, onScreen: ui.onScreenRoom(room)) else { recordEdge("edge-restore-stood-down", delay, restore); return }
                        // An opened review is being brought to its first line: that move owns the view.
                        if let landing = ui.reviewLandingTicket, ui.isCurrentScroll(landing) { recordEdge("edge-restore-stood-down-review", delay, restore); return }
                        recordEdge("edge-restore", delay, restore)
                        switch restore {
                        case .bottom: if following { followBottom(proxy) }
                        // Re-seating the reader keeps the row he is reading where it is on screen
                        // (its latest measured place), never just its top at the top.
                        case .top(let id): if reseatsReading, let place = readingPlace { reseat(place, proxy) } else { proxy.scrollTo(id, anchor: .top) }
                        case .none: return
                        }
                    }
                }
            }
            .onChange(of: replyRevision) { _, _ in glideToLatest(proxy) }
            .onChange(of: roomMessages.count) { old, new in recordMessagesChanged(old, new) }
            .onAppear { recordRoomAppeared() }
            .onChange(of: roomMessages.count) { old, new in
                let all = roomMessages
                // The window was last set for ui.handledCount messages. SwiftUI can skip a count
                // when replies land fast (45 -> 46 arrives without 44 -> 45), so holding from `old`
                // would drop the first drawn row, and everything under Jason would move up by its
                // height (blank-cache-1). Hold from the count the window was really set for. The
                // same skip can swallow a whole Send batch (blank-cache-2: 71 -> 72, then 77 -> 78),
                // so the prompt and Send rules also look at everything since that count.
                let handled = ui.handledCount ?? old
                pinnedPrompt = ReplyScroll.pinAfterAppend(oldCount: handled, messages: all, enabled: store.preferences.startRepliesAtPrompt, current: pinnedPrompt)
                let sent = ReplyScroll.sendResumesFollowing(oldCount: handled, messages: all, autoScroll: store.preferences.autoScrollReplies)
                // Answering a question while stepping through them stays with the questions;
                // the bar moves on once the answer lands.
                let answering = questionNav.isActive && (all.last { $0.author == ReplyScroll.userAuthor }.map { QuestionNavigator.isAnswer($0, in: all) } ?? false)
                if answering {
                    shownLimit = TranscriptWindow.holding(limit: shownLimit, oldCount: handled, newCount: new, readingIndex: readingIndex(in: all))
                } else if sent {
                    // Sending ends a question jump; the room is back to its normal window.
                    questionNav.end(); shownLimit = RoomDisplayWindow.normal; ui.linkReach = nil; ui.linkTarget = nil; ui.resetSpan()
                    resume(.send); newReplies = false
                    // Stacked prompts form one set: keep the first while it's still on screen.
                    let currentTop = roundPrompt.flatMap { rowFrames.frames[$0]?.minY }
                    if !TranscriptFlow.keepsRoundPrompt(currentTop: currentTop, viewport: rowFrames.viewport),
                       let mine = all.last(where: { $0.author == ReplyScroll.userAuthor }) {
                        roundPrompt = mine.id
                    }
                    // Sending takes you to the live end, like any chat.
                    if store.preferences.autoScrollReplies && messageSearch.isEmpty { followBottom(proxy) }
                } else {
                    // While Jason reads, the rows drawn above him and the row he is reading stay
                    // drawn however many arrive at once.
                    shownLimit = following ? TranscriptWindow.grown(limit: shownLimit, oldCount: old, newCount: new, following: true)
                        : TranscriptWindow.holding(limit: shownLimit, oldCount: handled, newCount: new, readingIndex: readingIndex(in: all))
                    // Reading a reply with an open review: keep that row exactly where it sat.
                    if !following, new > old, let place = stableReadingPlace ?? readingPlace,
                       HeldReviewScroll.reviewRows(open: Set(ui.heldReviews.open.keys), messageOf: ui.reviewMessages).contains(place.id) {
                        holdReviewRow(place, proxy)
                    }
                }
                // The window now reflects these messages (RoomUI.drawnLimit).
                ui.handledCount = new
            }
        }
    }
}
/// What one column's transcript draws from, as values (typing-smooth). The column's body runs
/// whenever the store changes anything (a word of a reply in another room, a draft, a status
/// line, a timer); the transcript is the expensive part of it (its window of rows, their filters
/// and Builder receipt parsing, its geometry and scroll handlers), so it is drawn again only when
/// one of these changed. The room's own view state (RoomUI) is Observable and redraws it by itself.
/// Nothing is hidden or held back by this: the messages compared are all of the room's messages.
struct TranscriptInputs: Equatable {
    let room: UUID
    let messages: [Message]
    /// The last link to a message of this room. Without it, a room where nothing else changes was never
    /// redrawn to take the jump, and the click did nothing.
    var jump: Int = 0
    let heldAsks: [UUID]?
    let isOpen: Bool, isWriting: Bool, width: CGFloat
    var readingFocused: Bool = false
    let ui: ObjectIdentifier
    let busy: Bool, connecting: Bool, stopping: Bool
    let autoScroll: Bool, startAtPrompt: Bool, reduceMotion: Bool, behindTheScenes: Bool
    let canChange: Bool, storageError: Bool, shownBeside: Bool, livePanes: Bool
    /// The streaming teammates' seats (open room only), their sign-in, who can be retried here,
    /// sent-but-undelivered answers to open questions, and Builder messages that can be stopped.
    let seats: [[String]]
    let signedIn: [Bool]
    let retryable: [String]
    let pendingAnswers: [UUID: String]
    let stoppable: Set<UUID>
    /// Question clicks waiting out their Undo in this room (QuestionClicks).
    var clicks: [UUID: QuestionClicks.Pending] = [:]
    /// Buttons on messages that didn't reach an OpenClaw teammate, which follow that seat's state.
    var problems: [UUID: String] = [:]
}
/// A column's transcript, drawn from a copy of its column but compared by `inputs` only
/// (TranscriptInputs). Same view, same code, same handlers; it just isn't rebuilt for nothing.
struct RoomTranscriptHost: View, Equatable {
    let column: RoomColumn
    let inputs: TranscriptInputs
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.inputs == rhs.inputs }
    var body: some View {
        let _ = TranscriptDraws.note(inputs.room)
        column.transcript
    }
}
/// How many times each room's transcript was drawn (tests and agent-test reports; a counter).
@MainActor enum TranscriptDraws {
    private(set) static var counts: [UUID: Int] = [:]
    static func note(_ room: UUID) { counts[room, default: 0] += 1 }
    static func count(_ room: UUID) -> Int { counts[room] ?? 0 }
}
/// The line under the drawn rows while newer messages are not drawn yet (TranscriptSpan): they are
/// drawn as Jason scrolls toward them, or all at once with Latest. Fixed height, so it never jitters.
struct TranscriptNewerBelow: View {
    let count: Int
    var body: some View {
        Text(count == 1 ? "1 newer message below" : "\(count) newer messages below")
            .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity).frame(height: 24).accessibilityLabel("\(count) newer messages below. Scroll down or choose Latest.")
    }
}
struct TranscriptMessageRow: View, Equatable {
    let message: Message
    let query: String
    let selectedHit: SearchHit?
    let seat: Seat?
    let reduceMotion: Bool
    var canStop = false
    var stop: () -> Void = {}
    var retry: (() -> Void)? = nil
    /// eve-busy-1: the one button for a message that didn't reach this teammate.
    var problemAction: TeammateSendProblem.Action? = nil
    var problemDisabled = false
    var resolveProblem: ((TeammateSendProblem.Action) -> Void)? = nil
    var retryDisabled = false
    /// eve-reply-wait-1: Retry on an interrupted Builder receipt (puts its brief back in the composer).
    var retryAttempt: (() -> Void)? = nil
    /// Jason's blue U / green R marker; nil hides it (companion rooms, older messages).
    var toggleRead: (() -> Void)? = nil
    var revealFile: ((String) -> Void)? = nil
    /// Jason's controls on a teammate's question; nil shows it read-only (companion rooms).
    var askActions: JasonAskChoices.Actions? = nil
    /// This row's question click waiting out its Undo (QuestionClicks), if any.
    var click: QuestionClicks.Pending? = nil
    /// Jason's answer to this row's question, sent but not yet delivered (JasonAsks.pendingAnswer).
    var pendingAnswer: String? = nil
    /// Share to a teammate's room (Polish 3); nil hides it (unfinished replies, Builder lines).
    var share: MessageShareContext? = nil
    /// The user's Save / Discard on memory writes held from this reply (MemoryProvenance).
    var heldActions: HeldMemoryActions? = nil
    /// A reply with no new output for 10+ minutes says so on its card, with this room's actions.
    var stalled: StalledReplyActions? = nil
    /// focused-update-1: names this message didn't reach, which of them can be sent to now,
    /// and the one-click send.
    var missedReady: Set<String> = []
    var sendMissed: ((String) -> Void)? = nil
    var pausedJobs: [BackgroundJobChain.Choice] = []
    var continueJob: ((UUID) -> Void)? = nil
    /// Retry on an ended background job's own line (nil when it can't be retried).
    var retryJob: (() -> Void)? = nil
    /// openrouter-citizens: Retry on the person's undelivered message in an OpenRouter
    /// one-on-one. Only this click ever sends it again.
    var openRouterRetry: (() -> Void)? = nil
    var openRouterRetryDisabled = false
    /// A link clicked in this message. It names the store, the room and the message, none of which
    /// change for a row, so it takes no part in ==.
    var openLink: ((URL) -> OpenURLAction.Result)? = nil
    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.pausedJobs == rhs.pausedJobs, (lhs.continueJob == nil) == (rhs.continueJob == nil), (lhs.retryJob == nil) == (rhs.retryJob == nil) else { return false }
        return (lhs.openRouterRetry == nil) == (rhs.openRouterRetry == nil) && lhs.openRouterRetryDisabled == rhs.openRouterRetryDisabled && lhs.message.openRouterReceipt == rhs.message.openRouterReceipt &&
        lhs.message.missedHandoffs == rhs.message.missedHandoffs && lhs.message.imagesNotDelivered == rhs.message.imagesNotDelivered && lhs.missedReady == rhs.missedReady && (lhs.sendMissed == nil) == (rhs.sendMissed == nil) &&
        lhs.share == rhs.share && lhs.message.heldMemory == rhs.message.heldMemory && (lhs.heldActions == nil) == (rhs.heldActions == nil) && lhs.message.ask == rhs.message.ask && lhs.pendingAnswer == rhs.pendingAnswer && lhs.click == rhs.click && (lhs.askActions == nil) == (rhs.askActions == nil) &&
        lhs.message.handoffNames == rhs.message.handoffNames && lhs.message.sendProblem == rhs.message.sendProblem && lhs.problemAction == rhs.problemAction && lhs.problemDisabled == rhs.problemDisabled && (lhs.retry == nil) == (rhs.retry == nil) && lhs.retryDisabled == rhs.retryDisabled && (lhs.retryAttempt == nil) == (rhs.retryAttempt == nil) &&
        lhs.message.unread == rhs.message.unread && (lhs.toggleRead == nil) == (rhs.toggleRead == nil) &&
        lhs.message.id == rhs.message.id && lhs.message.text == rhs.message.text && lhs.message.state == rhs.message.state && lhs.message.detail == rhs.message.detail && lhs.message.workspaceNotice == rhs.message.workspaceNotice && lhs.message.replyDetails == rhs.message.replyDetails && lhs.message.providerFailure == rhs.message.providerFailure && lhs.message.author == rhs.message.author && lhs.message.createdAt == rhs.message.createdAt && (lhs.message.attachments ?? []).map(\.id) == (rhs.message.attachments ?? []).map(\.id) && lhs.query == rhs.query && lhs.selectedHit?.id == rhs.selectedHit?.id && lhs.reduceMotion == rhs.reduceMotion && lhs.canStop == rhs.canStop && lhs.seat?.state == rhs.seat?.state && lhs.seat?.activity == rhs.seat?.activity && lhs.seat?.lastEventAt == rhs.seat?.lastEventAt
    }
    @State private var expanded = false
    @State private var hovering = false
    /// Tests and screenshots only: draw this message's card as if the pointer were over it, so
    /// the hover actions can be pictured off screen (Polish 4). Nil in the app.
    static var hoverForScreenshots: UUID?
    /// Keyboard users reveal Copy / Share by tabbing onto them (not only by pointer hover).
    private enum CardAction: Hashable { case copy, share }
    @FocusState private var focusedAction: CardAction?
    @AppStorage(BuilderReceiptLine.cardsKey, store: SilkwireDefaults.store) private var builderReceiptCards = false
    @AppStorage(BehindTheScenes.key, store: SilkwireDefaults.store) private var behindTheScenes = false
    /// A hidden machinery line keeps its id (scroll anchors) but takes no space and adds no noise.
    private var hiddenRow: some View { Color.clear.frame(height: 0).id(message.id).accessibilityHidden(true) }
    var body: some View {
        // Quiet chat: behind-the-scenes lines stay hidden unless Jason turns them on in Settings.
        if query.isEmpty, !behindTheScenes, !expanded, BehindTheScenes.hides(message) { hiddenRow }
        // Builder receipts collapse into a compact activity bar; full details stay one click away.
        else if message.author == "Builder", query.isEmpty {
            if builderReceiptCards || expanded { BuilderActivityBar(message: message, reduceMotion: reduceMotion, stop: canStop ? stop : nil, retry: retryAttempt).typeToRoomKeepsClick() }
            else { BuilderReceiptLine(message: message, stop: canStop ? stop : nil, retry: retryAttempt, expand: { expanded = true }).typeToRoomKeepsClick() }
        }
        // Automatic rounds must never look like another click by Jason.
        else if query.isEmpty, ConversationStore.isPassContinuation(message), message.state == "sent", !expanded { continuationLine }
        // Jason already knows what he wrote: his sent messages fold to one line until clicked.
        // Your prompt arrives already collapsed (no full card that then shrinks).
        else if query.isEmpty, message.author == ReplyScroll.userAuthor, ["sending", "sent"].contains(message.state), !expanded { jasonLine }
        else { standardBody }
    }
    private var continuationLine: some View {
        Button { expanded = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath").font(.caption)
                Text(message.detail == BackgroundJobText.followUpDetail ? "Silkwire · Asked for an explanation of a background result" : "Silkwire · Continuing your Pass automatically").font(.caption).lineLimit(1)
                Spacer(minLength: 8)
                if let date = message.createdAt { TranscriptMessageTime(date: date).font(.system(size: 10)) }
                Image(systemName: "chevron.down").font(.system(size: 10))
            }.foregroundStyle(.secondary).contentShape(Rectangle())
        }.buttonStyle(.plain).typeToRoomKeepsClick().padding(.horizontal, 18).padding(.vertical, 5).id(message.id)
        .help(fullTimePrefix + "The next round of the same Pass, not another click. Show details.")
        .accessibilityLabel("Silkwire continued your existing Pass automatically. " + fullTimePrefix + "Show details.")
    }
    private var jasonSummary: String {
        if message.text.hasPrefix("Pass. "), message.text.prefix(80).contains(" is passing: ") { return "Passed — the team keeps going" }
        let lines = message.text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = lines.first else { return (message.attachments ?? []).isEmpty ? "" : "Attachments" }
        return lines.count > 1 ? first + " …" : first
    }
    private var jasonLine: some View {
        Button { expanded = true } label: {
            HStack(spacing: 9) {
                JasonAvatar(size: 22)
                Text(SetupModel.shared.label(for: message.author)).font(.system(size: 15, weight: .semibold)).foregroundStyle(SilkwireTheme.identity(message.author))
                Text(jasonSummary).lineLimit(1).truncationMode(.tail).foregroundStyle(.secondary)
                if let count = message.attachments?.count, count > 0 { Label("\(count)", systemImage: "paperclip").font(.caption).foregroundStyle(.secondary) }
                Spacer(minLength: 8)
                if let date = message.createdAt { TranscriptMessageTime(date: date).font(.system(size: 12).monospacedDigit()).foregroundStyle(SilkwireTheme.inkSoft) }
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(SilkwireTheme.inkSoft)
            }.font(SilkwireReadingType.body(15)).contentShape(Rectangle())
        }.buttonStyle(.plain).frame(minHeight: 22).silkwireCard(SilkwireTheme.jasonBubble, padding: 9).typeToRoomKeepsClick().id(message.id)
        .help(fullTimePrefix + "Show your full message").accessibilityLabel("Your message: " + jasonSummary + ". " + fullTimePrefix + "Show full message")
    }
    /// The teammate's name only (Polish 4). The model it ran is kept on the message and shown only
    /// on Teammates ("Last reply").
    private var authorHeading: String { SetupModel.shared.label(for: message.author) }
    @Environment(\.transcriptClock) private var clock
    /// "Monday, December 7, 2026 at 12:10 AM. ": a folded row's full date and time, for hover and VoiceOver.
    private var fullTimePrefix: String { message.createdAt.map { TranscriptTime.full($0, clock) + ". " } ?? "" }
    @ViewBuilder private var messageAvatar: some View {
        if message.author == ReplyScroll.userAuthor {
            JasonAvatar(size: 26)
        } else if let agent = TeammateAuthors.agent(for: message.author) {
            TeammateLogoAvatar(agent: agent, name: SetupModel.shared.label(for: message.author), size: 26)
        } else {
            InitialCircle(name: message.author, size: 26)
        }
    }
    @ViewBuilder private var transcriptText: some View {
        if query.isEmpty, message.detail == BackgroundJobText.limitDetail {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(message.text).textSelection(.enabled)
                if let task = pausedJobs.first, let continueJob {
                    BackgroundJobContinueButton(job: task, action: continueJob).typeToRoomKeepsClick()
                }
            }
        } else if query.isEmpty, message.detail == BackgroundJobText.chooserDetail, !pausedJobs.isEmpty, let continueJob {
            Text(BackgroundJobText.chooserQuestion)
            ForEach(pausedJobs) { task in
                BackgroundJobContinueButton(job: task, namesTask: true, action: continueJob).typeToRoomKeepsClick()
            }
        } else if !message.text.isEmpty {
            if query.isEmpty, let card = webCard { MessageMarkdown(source: card.lead).equatable() }
            else if !query.isEmpty { SearchMessage(message: message, query: query, selected: selectedHit) }
            // Beta 16 polish: your own words get more contrast than teammates' text.
            else if message.author == ReplyScroll.userAuthor { Text(message.text).foregroundStyle(SilkwireTheme.userInk).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            else { MessageMarkdown(source: message.text, fileLinks: true, handoffNames: message.handoffNames ?? [:]).equatable().environment(\.messageShare, share)
                // Made here, with the row, so a redraw of the room never redraws every link.
                .environment(\.openURL, OpenURLAction { [openLink] url in openLink?(url) ?? .systemAction }) }
        } else if message.state == "queued" { Text("Waiting to start…").foregroundStyle(.secondary).font(.callout) }
    }
    /// A web check that worked: its first two lines and the picture; the rest is in Details. While
    /// Find is open the whole text shows, so a match is never inside something closed.
    private var webCard: WebCheckCard? { query.isEmpty ? WebCheckCard(message) : nil }
    private var standardBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                messageAvatar
                Text(authorHeading).font(.system(size: 15, weight: .semibold)).foregroundStyle(SilkwireTheme.identity(message.author))
                // One status per teammate: while replying, the card's footer carries it.
                // Honest problem states keep their word and gain an icon, in the attention color.
                if message.state != "streaming" || seat == nil {
                    if ["failed", "unconfirmed"].contains(message.state) {
                        Label(label(message.state), systemImage: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(SilkwireTheme.attention)
                    } else if message.state != "completed" { Text(label(message.state)).font(.system(size: 12)).foregroundStyle(SilkwireTheme.inkSoft) }
                    // A finished reply needs no "Done" label; only states worth noticing show.
                }
                Spacer()
                // Secondary actions appear on hover (they stay reachable for VoiceOver).
                HStack(spacing: 8) {
                    // Copy, then Share beside it (Polish 3). Send to Builder moved to the card's
                    // right-click menu; Share to Today is gone from the card.
                    if !message.text.isEmpty { CopyFeedbackButton(text: message.text, title: "Copy message").focused($focusedAction, equals: .copy) }
                    if let share { MessageShareButton(kind: .message, text: message.text, context: share).focused($focusedAction, equals: .share) }
                }.opacity(TranscriptCardActions.visible(hovering: hovering || Self.hoverForScreenshots == message.id, keyboardFocused: focusedAction != nil) ? 1 : 0).typeToRoomKeepsClick()
                if expanded, message.author == ReplyScroll.userAuthor || ConversationStore.isPassContinuation(message) { Button("Collapse") { expanded = false }.buttonStyle(.borderless).font(.system(size: 11)).typeToRoomKeepsClick() }
                if let unread = message.unread, let toggleRead { ReadMarkBadge(unread: unread, toggle: toggleRead).typeToRoomKeepsClick() }
                if let date = message.createdAt { TranscriptMessageTime(date: date).font(.system(size: 12).monospacedDigit()).foregroundStyle(SilkwireTheme.inkSoft) }
                // How long this reply's own turn took, not counting time waiting in line (Nov 19).
                if let took = message.replyDurationLabel { Text("took " + took).font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary).help("Time from this teammate starting their turn to finishing it. Waiting in line isn't counted.") }
            }
            transcriptText
            // What OpenRouter reported for this reply: the model it ran, tokens and cost.
            if let receipt = message.openRouterReceipt, message.author != ReplyScroll.userAuthor {
                Text((receipt.model ?? "Model not reported") + " · pay per use · " + receipt.costAndUsage).font(.system(size: 12)).foregroundStyle(SilkwireTheme.inkSoft).textSelection(.enabled)
            }
            // Questions polish: the question and its choices inside the teammate's own message.
            if query.isEmpty, let ask = message.ask {
                JasonAskChoices(ask: ask, author: SetupModel.shared.label(for: message.author), actions: askActions, pending: pendingAnswer, click: click).typeToRoomKeepsClick()
            }
            // While streaming, the single status line below (AgentStatus) says what's happening; no duplicate here.
            else if message.state == "streaming", seat == nil { Text("Working on your request…").foregroundStyle(.secondary).font(.callout) }
            ForEach(message.attachments ?? []) { attachment in
                if attachment.isImage, message.author == "Web inspection" { InspectionImagePreview(attachment: attachment).typeToRoomKeepsClick() }
                else { AttachmentPreview(attachment: attachment).equatable().typeToRoomKeepsClick() }
            }
            if message.state == "streaming", let seat, seat.active, let stalled { StalledReplyNote(seat: seat, actions: stalled).typeToRoomKeepsClick() }
            // No "Replying · 0:03" footer: it moved down with every new line and vanished at the
            // end, two extra jumps per reply. The strip under the chat says who is replying.
            if let note = message.workspaceNotice {
                Text(note).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let problem = message.sendProblem {
                SendProblemNote(problem: problem, action: problemAction, disabled: problemDisabled, perform: resolveProblem ?? { _ in }).typeToRoomKeepsClick()
            } else if let failure = message.providerFailure {
                ProviderFailureNote(failure: failure, hasPartial: !message.text.isEmpty).typeToRoomKeepsClick()
            } else if webCard == nil, let detail = message.detail, detail != message.workspaceNotice, !detail.isEmpty, !TeammateRunReport.isReport(detail),
                      ![BackgroundJobText.limitDetail, BackgroundJobText.chooserDetail].contains(detail) { Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            if let card = webCard { if !card.details.isEmpty { QuietDetails(card.details).typeToRoomKeepsClick() } }
            else if let details = message.replyDetails, !details.notes.isEmpty { QuietDetails(details).typeToRoomKeepsClick() }
            if let missed = message.missedHandoffs, missed.contains(where: { $0.sent != true }) { MissedHandoffsLine(missed: missed, ready: missedReady, send: sendMissed).typeToRoomKeepsClick() }
            if let notDelivered = message.imagesNotDelivered {
                Label(notDelivered, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Color.orange).textSelection(.enabled)
            }
            if let retryJob { BackgroundJobRetryButton(title: "this job", action: retryJob).typeToRoomKeepsClick() }
            if let openRouterRetry {
                Button("Retry", action: openRouterRetry).controlSize(.small).disabled(openRouterRetryDisabled)
                    .help("Sends this message once more. Nothing is ever resent by itself.").typeToRoomKeepsClick()
            }
            if message.sendProblem == nil, let retry {
                Button("Reconnect", action: retry).buttonStyle(.link).font(.caption).disabled(retryDisabled)
                    .help("Reconnect this teammate in this room. Nothing is resent.").typeToRoomKeepsClick()
            }
            if let held = message.heldMemory, !held.isEmpty, let heldActions { HeldMemoryList(items: held, actions: heldActions, endAnchor: HeldReviewScroll.listEndAnchor(message.id)).typeToRoomKeepsClick() }
            if message.author == ReplyScroll.userAuthor, let revealFile, let file = ComposerFiles.fileName(inNote: message.text) {
                Button("Show in Finder") { revealFile(file) }.buttonStyle(.link).font(.caption).typeToRoomKeepsClick()
            }
        }.font(SilkwireReadingType.body(15)).foregroundStyle(SilkwireTheme.bodyInk).lineSpacing(4)
        .silkwireCard(message.author == ReplyScroll.userAuthor ? SilkwireTheme.jasonBubble : SilkwireTheme.agentBubble)
        .onHover { hovering = $0 }.id(message.id)
    }
    private func label(_ state: String) -> String {
        if state == "paused" { return "Paused" }
        if let problem = message.sendProblem, ["failed", "unconfirmed"].contains(state) { return problem.stateLabel }
        // An OpenRouter reply with Retry names its problem in plain words.
        if openRouterRetry != nil, state == "unconfirmed" { return "Delivery not confirmed" }
        if openRouterRetry != nil, state == "failed" { return "Not delivered" }
        if message.imagesNotDelivered != nil, ["completed", "failed"].contains(state) { return "Needs attention" }
        return ["skipped":"Skipped", "queued":"Queued", "sending":"Sending", "streaming":"Replying", "completed":"Done", "interrupted":"Stopped", "cancelled":"Not sent", "unconfirmed":"Outcome unconfirmed", "failed":"Needs attention", "sent":"Sent"][state] ?? state
    }
}
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var onQuit: (() -> Void)?
    func applicationWillFinishLaunching(_ notification: Notification) { AppearanceFollow.shared.applySaved() }
    func applicationDidFinishLaunching(_ notification: Notification) { AppearanceFollow.shared.applySaved(); NSApp.setActivationPolicy(AgentTestOffscreen.active ? .accessory : .regular); if !WorkspaceEnvironment.current.agentTest && ProcessInfo.processInfo.environment["SILKWIRE_ACCEPTANCE"] == nil { NSApp.activate(ignoringOtherApps: true) } }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        NotificationCenter.default.post(name: Notification.Name("SilkwireDismissEditors"), object: nil)
        for window in sender.windows { if let sheet = window.attachedSheet { window.endSheet(sheet) } }
        #if SILKWIRE_SPARKLE
        if SparkleUpdate.shared.quitNeedsPreparation {
            Task { @MainActor in await SparkleUpdate.shared.finishForQuit(); sender.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        }
        #endif
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        onQuit?()
        StagingFirstLaunch.announceQuit()
    }
}
/// Entry point. The launch guard runs before SwiftUI starts and before ConversationStore
/// opens anything: the wrong copy, or an older build than the library's last one, stops at
/// one window and never reads or writes the library beyond the guard's own record file.
#if !SILKWIRE_TEST_HARNESS
@main
#endif
enum SilkwireLauncher {
    @MainActor static func main() {
        // A private agent test asked to stay off every screen sets that up before any window
        // exists, or stops here without showing one (AgentTestOffscreen).
        if AgentTestOffscreen.requested {
            guard AgentTestOffscreen.install() else { FileHandle.standardError.write(Data("Offscreen agent test could not keep windows off screen; nothing shown.\n".utf8)); exit(78) }
        }
        if StagingInstaller.isUpdaterTestBuild, StagingInstaller.testInstallContext == nil {
            fputs("Launch this rehearsal app only from a marked disposable updater folder.\n", stderr)
            exit(78)
        }
        let environment = WorkspaceEnvironment.current, own = LaunchGuard.Build.current
        if let refusal = LaunchGuard.check(environment: environment, own: own) {
            // An offscreen test never shows the guard's alert (it would take the screen).
            if AgentTestOffscreen.active { FileHandle.standardError.write(Data((refusal.title + "\n").utf8)); exit(78) }
            LaunchGuardWindow.run(refusal, own: own)
            return
        }
        StagingFirstLaunch.registerLaunch()
        // This first look takes no lock and saves nothing. The store checks again under the
        // existing locks, validates without writing, and publishes the record before saving.
        // Before any window exists, so the first frame is already the saved choice or the Mac's.
        _ = NSApplication.shared
        AppearanceFollow.shared.applySaved()
        SilkwireNativeApp.main()
    }
}
@MainActor enum LaunchGuardWindow {
    static func run(_ refusal: LaunchGuard.Refusal, own: LaunchGuard.Build) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = refusal.title
        alert.informativeText = refusal.detail(bundle: Bundle.main.bundleURL, own: own)
        if refusal.offersInstalledCopy { alert.addButton(withTitle: "Open the installed copy") }
        alert.addButton(withTitle: "Quit")
        let response = alert.runModal()
        guard refusal.offersInstalledCopy, response == .alertFirstButtonReturn else { return }
        // Open it after this process exits: both share one identity, so opening it now would
        // only bring this copy forward again.
        do { try StagingInstaller.relaunchAfterExit(refusal.installed) }
        catch {
            let configuration = NSWorkspace.OpenConfiguration(); configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: refusal.installed, configuration: configuration)
        }
    }
}
struct SilkwireNativeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    // Background work is on: run steps go to the job host and the room stays free.
    // BackgroundJobBootstrap opens each conversation's host at library bootstrap.
    // Held, not observed (typing-smooth): as a StateObject every change anywhere in the store
    // (each word of a reply in any room, each draft commit) ran this body again, and the window
    // was then checked from its root for changed preferences and environment, about a quarter of
    // every redraw. The window's views observe the store themselves; so do the two menu commands.
    #if SILKWIRE_UPDATER_TEST
    @State private var store = ConversationStore(backgroundJobs: UpdaterRehearsalJobs.wiring())
    #else
    @State private var store = ConversationStore(backgroundJobs: (WorkspaceEnvironment.current.remoteTest || WorkspaceEnvironment.current.agentTest) ? nil : BackgroundJobBootstrap.application?.wiring)
    #endif
    @StateObject private var notifications = CompletionNotifications()
    var body: some Scene {
        WindowGroup(WorkspaceEnvironment.title) {
            ConversationView(store: store, notifications: notifications).disabled(store.updateProtectingLibrary).task {
                delegate.onQuit = { store.shutdown(); if store.environment.remoteConnectionsEnabled { RemoteOpenClawRuntimes.closeAll() } }
                #if SILKWIRE_UPDATER_TEST
                // Before the storage check: a rehearsal reports a library that failed to open, too.
                RehearsalControl.start(store)
                #endif
                // The first launch of an update that couldn't open the library tells the helper why.
                if let problem = store.storageError { StagingFirstLaunch.reportUnusableLibrary(problem, claimed: LaunchGuard.movedRecordForward) }
                if store.storageError != nil { return }
                // An update is complete only once this build has checked the library (tests 10b, 10c).
                await StagingFirstLaunch.verifyAfterUpdate(store)
                await StagingFirstLaunch.checkAfterPausedUpdate(store)
                #if SILKWIRE_UPDATER_TEST
                await UpdaterRehearsalJobs.runIfRequested(store)
                return
                #endif
                if store.environment.remoteTest {
                    NSApp.dockTile.badgeLabel = "TEST"
                    store.status = "Private remote test · open Connections to set up and authorize a remote teammate."
                    return
                }
                if store.environment.agentTest {
                    await AgentTestSession.start(store: store)
                    return
                }
                if store.environment.staging, !AppEdition.isBeta { NSApp.dockTile.badgeLabel = "STG" }
                #if SILKWIRE_STAGING
                if store.environment.staging, !AppEdition.isBeta, let check = ProcessInfo.processInfo.environment["SILKWIRE_STAGING_CHECK"], UUID(uuidString: check) != nil { await store.runStagingCheck(); return }
                #endif
                if ProcessInfo.processInfo.environment["SILKWIRE_ACCEPTANCE"] == nil && Bundle.main.bundleIdentifier != "app.silkwire.verification" {
                    notifications.refresh()
                    store.completionHandler = { title in notifications.completed(title: title, enabled: store.preferences.completionChime) }
                }
                // An installer that died mid-install must not keep every job waiting:
                // release its exclusive lane once the kernel proves its whole workload ended,
                // and keep re-checking while something it may have started still runs.
                if !store.environment.preview, await StagingInstallLane.application.recoverInterrupted().contains(where: { if case .retained = $0 { return true }; return false }) {
                    StagingInstallLane.application.keepRecovering()
                }
                await store.start()
            }
        }.windowStyle(.hiddenTitleBar).defaultSize(width: 1200, height: 900).commands {
            CommandGroup(replacing: .newItem) { NewRoomCommand(store: store) }
            CommandGroup(replacing: .sidebar) { SidebarCommand(store: store) }
            #if SILKWIRE_SPARKLE
            CommandMenu("Update") {
                Button("Check for Updates…") { SparkleUpdate.shared.check(store) }
                    .disabled(store.storageError != nil || store.updateProtectingLibrary)
                if !AppEdition.isBeta {
                    Button("Install from File…") { store.stagingChooseAppPresented = true }
                        .disabled(store.updateProtectingLibrary)
                }
            }
            #endif
            CommandGroup(replacing: .appInfo) {
                Button("About Silkwire") { AboutChrome.shared.about = true }
            }
            CommandGroup(replacing: .help) {
                HelpMenuCommands(store: store)
            }
        }
        Settings { NativeSettingsView(store: store, notifications: notifications) }
    }
}

/// File › New Room…, enabled while rooms can change. Observes the store itself, so the app's
/// scene never has to (SilkwireNativeApp).
private struct NewRoomCommand: View {
    @ObservedObject var store: ConversationStore
    var body: some View {
        Button("New Room…") { store.newConversationPresented = true }.keyboardShortcut("n", modifiers: .command).disabled(!store.canChangeConversation)
    }
}
/// View › Hide Sidebar / Show Sidebar.
/// An active reply can cross the threshold without a provider event or a window redraw.
private struct SidebarStallClock<Content: View>: View {
    let firstStall: Date
    @ViewBuilder let content: (Date) -> Content
    @State private var lastTick = Date.distantPast
    /// A picture suite's fixed clock (Polish 4); nil in the app.
    @Environment(\.silkwireFixedNow) private var fixed

    var body: some View {
        if let fixed { content(fixed) } else { live }
    }
    private var live: some View {
        content(max(lastTick, Date()))
            .task(id: firstStall) {
                while !Task.isCancelled {
                    let elapsed = Date().timeIntervalSince(firstStall)
                    let delay = elapsed < 0 ? -elapsed : 60 - elapsed.truncatingRemainder(dividingBy: 60)
                    do { try await Task.sleep(for: .seconds(delay)) }
                    catch { return }
                    guard !Task.isCancelled else { return }
                    lastTick = Date()
                }
            }
    }
}

private struct SidebarCommand: View {
    @ObservedObject var store: ConversationStore
    var body: some View {
        Button(store.preferences.sidebarVisible ? "Hide Sidebar" : "Show Sidebar") { store.setSidebarVisible(!store.preferences.sidebarVisible) }.keyboardShortcut("s", modifiers: [.control, .command])
    }
}
/// A small visible grip on a draggable edge, so thin borders read as resizable
/// (Jason). The grab area is wider than the grip; the cursor shows left-right arrows.
private struct ResizeGrip: View {
    @State private var hovering = false
    var body: some View {
        ZStack {
            Color.clear.frame(width: 12)
            Capsule().fill(Color.secondary.opacity(hovering ? 0.8 : 0.45)).frame(width: 4, height: 36)
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .help("Drag to resize")
    }
}

/// A small horizontal grip on the composer's top edge: drag up for a taller writing space.
private struct HeightGrip: View {
    @State private var hovering = false
    var body: some View {
        ZStack {
            Color.clear.frame(height: 12)
            Capsule().fill(Color.secondary.opacity(hovering ? 0.8 : 0.45)).frame(width: 36, height: 4)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
        }
        .help("Drag to resize")
    }
}

/// The finished top shared by side panels: rounded upper corners, square bottom.
enum PanelTop {
    static let radius: CGFloat = 12
    static var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: radius, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: radius, style: .continuous)
    }
}

extension View {
    /// Places another view to this one's right, top-aligned (used for a second silo).
    func alongside<Other: View>(leading: Bool = false, @ViewBuilder _ other: () -> Other) -> some View {
        HStack(alignment: .top, spacing: 0) { if leading { other(); self } else { self; other() } }
    }
}

private func contextComponentName(_ key: String) -> String {
    ["instructionsAndCapabilities": "Instructions and access", "projectBrief": "Project brief", "savedNotes": "Saved notes", "taskBoardsAndReceipts": "Work records", "history": "Room history", "currentReplies": "Current team replies", "userMessageAndAttachments": "Your message and text files", "assembly": "Formatting"][key] ?? key
}

/// Where the transcript's content ends (above the reserved room), in the viewport's space.
private struct TranscriptEndMeasurement: Equatable {
    let y: CGFloat
    let drawsNewest: Bool
    let content: UInt64
}

private struct TranscriptEndY: PreferenceKey {
    static var defaultValue: TranscriptEndMeasurement? = nil
    static func reduce(value: inout TranscriptEndMeasurement?, nextValue: () -> TranscriptEndMeasurement?) { value = nextValue() ?? value }
}


