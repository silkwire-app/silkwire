import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Workbench state shared by the drawer, the rail badge and the window-wide Edit sheet and
/// large screenshot view. It reads the saved board only; it never claims who is working now.
@MainActor final class WorkbenchPresenter: ObservableObject {
    static let shared = WorkbenchPresenter()
    @Published var board: FeatureBoard?
    @Published var error: String?
    /// The card open as a page in the drawer, or nil for the list.
    @Published var openCard: String?
    @Published var parkedOpen = true
    @Published var installedOpen = false
    /// Next Build at the top of Forge: closed shows its title and summary; open lists the
    /// release's features and steps (Forge phase 1).
    @Published var nextBuildOpen = false
    /// The library's combined-build records, read with the board. Next Build reads "Included"
    /// only from the latest one for its release.
    @Published private(set) var combinedBuilds: [CombinedBuildRecord] = []
    @Published var evidenceOpen: Set<String> = []
    @Published var editing: FeatureEditorSnapshot?
    @Published var lightbox: WorkbenchLightbox?
    /// The list row that gets focus back after Back (⌘[).
    @Published var returnFocus: String?
    @Published var copied: String?
    /// A section of the open card to scroll to once ("checks", "screenshots").
    @Published var scrollTo: String?
    /// A saved room message to open: the window opens its room and lands on it.
    @Published var openMessage: FeatureDiscussion?
    private(set) var projectID: UUID?
    /// What the card's main button last did, shown on the card ("Claude’s room already has a draft…").
    @Published var sendNotice: (card: String, text: String, warning: Bool)?
    /// Prompts put into a teammate's composer, waiting for Jason's own Send to link the request.
    /// Saved in the library (WorkbenchPendingFile), so the link outlives a quit like the draft does.
    @Published private(set) var pendingPrompts: [WorkbenchPendingPrompt] = []
    /// The library the waiting prompts were read from (read again when the library changes).
    private var pendingLibrary: URL?
    /// After Send placed a prompt: the window shows that composer fully and focuses it.
    /// When it takes the keyboard there, closing Workbench leaves the keyboard there too.
    @Published var composerReveal: ComposerReveal? {
        didSet { if let reveal = composerReveal, reveal.focus { WorkbenchFocus.target = reveal.room } }
    }
    /// Where Copy writes. Tests give it a private pasteboard so Jason's clipboard is never touched.
    var pasteboard: NSPasteboard = .general

    var youUp: Int { board.map { $0.drawerGroups.active.filter(\.needsJason).count } ?? 0 }

    func refresh(_ store: ConversationStore) {
        WorkbenchFocus.fallback = { [weak store] in store?.conversation.id }
        guard let id = store.conversation.projectID, let service = store.featuresService(project: id, room: store.conversation.id) else {
            board = nil; projectID = nil; error = store.environment.staging ? "Open a \(AppEdition.stagingWord)Project to use Forge." : nil; return
        }
        if projectID != id { projectID = id; openCard = nil; evidenceOpen = []; board = nil }
        do {
            let next = try service.read()
            if next.revision != board?.revision { error = nil }
            if next != board { board = next }
            let records = store.combinedBuildRecords()
            if records != combinedBuilds { combinedBuilds = records }
            if let open = openCard, !next.items.contains(where: { $0.id == open }) { openCard = nil }
        } catch { self.error = error.localizedDescription; board = nil }
        linkSentPrompts(store)
    }

    /// Next Build for the open Project's board, or nil when no card is planned for a release.
    var nextBuild: NextBuildSummary? { board.flatMap { NextBuildSummary.make(board: $0, records: combinedBuilds) } }

    /// Plans a card for a release, or for Later (nil). This changes the card's Target release
    /// and nothing else: the card isn't copied, and its stage, prompt and records stay as they are.
    /// Returns why nothing changed, or nil when it saved.
    @discardableResult func setRelease(_ item: FeatureItem, to release: String?, store: ConversationStore) -> String? {
        guard let board, let projectID, let service = store.featuresService(project: projectID, room: store.conversation.id) else { return "Forge unavailable." }
        let name = release.flatMap(ForgeRelease.normalized)
        guard release == nil || name != nil else { return "Name the release in one line of up to \(ForgeRelease.maximumLength) characters, like “Beta 16”." }
        guard let current = board.items.first(where: { $0.id == item.id }) else { return "This Forge card no longer exists." }
        guard current.targetRelease != name else { return nil }
        var updated = current; updated.targetRelease = name
        let reason = name.map { current.targetRelease == nil ? "Planned for " + $0 : "Moved to " + $0 } ?? "Moved to Later (no release)"
        do {
            self.board = try service.save(.init(expectedRevision: board.revision, item: updated, reason: reason), actor: ReplyScroll.userAuthor, roomID: store.conversation.id)
            return nil
        } catch { return error.localizedDescription }
    }

    // MARK: Send to

    /// The card's main button. A teammate: open their one-on-one room with the prompt in the
    /// composer, unsent, never over a draft already there. An outside builder: copy the prompt.
    /// Neither saves the card or marks work as started.
    /// Returns true when the prompt is in the teammate's composer (the panel then closes so the
    /// composer is in view; reopening Workbench shows the same card).
    @discardableResult func send(_ item: FeatureItem, store: ConversationStore) -> Bool {
        guard let to = item.destination else {
            sendNotice = (item.id, "Choose who it goes to under Send to.", true); return false
        }
        if WorkbenchDestination.isOutside(to) {
            copy(item, note: "Copied the prompt for " + WorkbenchDestination.name(to) + ". Paste it there; nothing on this card changed.")
            return false
        }
        let name = WorkbenchDestination.name(to)
        guard let room = Self.room(for: to, store: store) else {
            sendNotice = (item.id, name + " has no one-on-one room in this Project yet. Start one from the sidebar, then try again.", true); return false
        }
        let prompt = Self.composerPrompt(item)
        let project = store.conversation.projectID
        loadPending(store)
        switch store.placeInComposer(prompt, room: room.id) {
        case .placed, .alreadyThere:
            var next = pendingPrompts.filter { !($0.cardID == item.id && $0.roomID == room.id) }
            next.append(.init(projectID: project, roomID: room.id, cardID: item.id, to: to, version: item.version,
                              prompt: prompt, title: item.title, at: Date()))
            savePending(next, store: store)
            sendNotice = (item.id, "The prompt is in " + WorkbenchDestination.possessive(to) + " composer. Press Send there when you’re ready.", false)
            composerReveal = ComposerReveal(room: room.id)
            return true
        case .draftKept:
            sendNotice = (item.id, WorkbenchDestination.possessive(to) + " room already has a draft, so it was kept and the prompt wasn’t added. Send or clear that draft, then try again.", true)
            composerReveal = ComposerReveal(room: room.id, focus: false)
        case .refused(let reason):
            sendNotice = (item.id, WorkbenchDestination.possessive(to) + " room didn’t open. " + reason, true)
        }
        return false
    }

    /// "Open Claude’s room" (the builder's, or the reviewer's): the room the prompt went to, else
    /// that teammate's one-on-one room, opens with the keyboard in its composer. Returns true
    /// when it opened (the panel then closes and the keyboard stays in that composer).
    @discardableResult func openRoom(_ agent: String, for item: FeatureItem, store: ConversationStore) -> Bool {
        let name = WorkbenchDestination.name(agent)
        let sent = item.sentPrompts?.last { $0.to == agent }?.roomID
        let room = sent.flatMap { id in store.conversations.first { $0.id == id && !$0.archived && $0.projectID == store.conversation.projectID } }
            ?? Self.room(for: agent, store: store)
        guard let room else {
            sendNotice = (item.id, name + " has no one-on-one room in this Project yet. Start one from the sidebar, then try again.", true); return false
        }
        guard store.conversation.id == room.id || store.selectConversation(room.id) else {
            sendNotice = (item.id, store.roomSwitchNotice ?? "Finish or stop the current reply before opening another room.", true); return false
        }
        composerReveal = ComposerReveal(room: room.id)
        return true
    }

    func copy(_ item: FeatureItem, note: String? = nil) {
        pasteboard.clearContents()
        pasteboard.setString(item.prompt, forType: .string)
        copied = item.id
        if let note { sendNotice = (item.id, note, false) }
        Task { try? await Task.sleep(for: .seconds(1.6)); if copied == item.id { copied = nil } }
    }

    /// The teammate's one-on-one room in the open Project (newest first), never an archived room.
    static func room(for agent: String, store: ConversationStore) -> Conversation? {
        let project = store.conversation.projectID
        let rooms = ([store.conversation] + store.conversations.filter { $0.id != store.conversation.id })
            .filter { $0.projectID == project && !$0.archived && $0.focusedAgent == agent }
        return rooms.max { $0.updatedAt < $1.updatedAt }
    }

    /// The card's prompt, ending with the card it came from so the teammate (and the link) know it.
    static func composerPrompt(_ item: FeatureItem) -> String {
        item.prompt + "\n\n" + marker(item)
    }
    static func marker(_ item: FeatureItem) -> String { WorkbenchPendingPrompt.marker(card: item.id, version: item.version) }

    /// The card's prompt waiting unsent in a composer, if any.
    func pendingPrompt(for card: String) -> WorkbenchPendingPrompt? { pendingPrompts.last { $0.cardID == card } }

    /// Reads the saved waiting prompts once per library (at launch, or after a library switch).
    func loadPending(_ store: ConversationStore) {
        guard pendingLibrary != store.directory else { return }
        pendingLibrary = store.directory
        do { pendingPrompts = try WorkbenchPendingFile(library: store.directory).read() }
        catch { pendingPrompts = []; self.error = "Forge couldn’t read which prompts are waiting in a composer: " + error.localizedDescription }
    }
    /// Reads the waiting prompts from disk again, as a relaunch does.
    func reloadPending(_ store: ConversationStore) { pendingLibrary = nil; loadPending(store) }

    private func savePending(_ next: [WorkbenchPendingPrompt], store: ConversationStore) {
        pendingPrompts = next
        do { try WorkbenchPendingFile(library: store.directory).write(next) }
        catch { self.error = "Forge couldn’t save the link to the waiting prompt: " + error.localizedDescription }
    }

    /// After Jason's own Send: the first message he sent in that room since the prompt was put
    /// there links to the card if it carries the card (its marker line, or the prompt as it was),
    /// exactly once. A prompt cleared or replaced in the composer, or a different message sent
    /// first, drops the link for good (WorkbenchPendingPrompt.outcome).
    func linkSentPrompts(_ store: ConversationStore) {
        loadPending(store)
        guard !pendingPrompts.isEmpty else { return }
        var remaining: [WorkbenchPendingPrompt] = []
        for pending in pendingPrompts {
            switch pending.outcome(in: store.savedConversation(pending.roomID)) {
            case .wait: remaining.append(pending)
            case .drop: if sendNotice?.card == pending.cardID && sendNotice?.warning == false { sendNotice = nil }
            case .link(let messageID):
                guard let project = pending.projectID, let service = store.featuresService(project: project, room: pending.roomID) else { remaining.append(pending); continue }
                do {
                    let next = try service.recordSentPrompt(pending.cardID, to: pending.to, version: pending.version, roomID: pending.roomID, messageID: messageID)
                    if project == projectID { board = next }
                    if sendNotice?.card == pending.cardID { sendNotice = nil } // the card now says "Sent to…"
                } catch {
                    // A card deleted meanwhile has nothing to link to; anything else is tried again.
                    if (try? service.read())?.items.contains(where: { $0.id == pending.cardID }) == false { continue }
                    remaining.append(pending); self.error = error.localizedDescription
                }
            }
        }
        if remaining != pendingPrompts { savePending(remaining, store: store) }
    }

    func edit(_ item: FeatureItem, store: ConversationStore) {
        guard let board else { return }
        editing = .init(projectID: board.projectID, roomID: store.conversation.id, revision: board.revision, item: item)
    }
}

struct WorkbenchLightbox: Identifiable, Equatable {
    var id: String { itemID + ":" + current }
    let projectID: UUID
    let roomID: UUID
    let itemID: String
    let builder: String
    let group: [FeatureScreenshot]
    var current: String
}

struct FeaturesDrawer: View {
    @ObservedObject var store: ConversationStore
    var close: () -> Void
    var showFutureItem: (UUID) -> Void
    @ObservedObject var presenter: WorkbenchPresenter
    /// The list takes keyboard focus as one control: ↑/↓ move the highlighted row, Return opens it.
    @FocusState private var listFocused: Bool
    /// Each drawn row's frame in the list's own space: a dragged card lands on the card drawn
    /// under the pointer.
    @State private var rowFrames: [String: CGRect] = [:]
    /// The card being dragged and where the pointer is (cleared by SwiftUI if the drag is cancelled).
    @GestureState private var press: WorkbenchPress?
    /// Set while a drag runs, so letting go doesn't also open the card.
    @State private var draggedID: String?
    private static let listSpace = "workbench.list"
    private let refreshTimer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    @MainActor init(store: ConversationStore, close: @escaping () -> Void, showFutureItem: @escaping (UUID) -> Void = { _ in },
                    presenter: WorkbenchPresenter? = nil, initiallyOpen: String? = nil) {
        let presenter = presenter ?? .shared
        self.store = store
        self.close = close
        self.showFutureItem = showFutureItem
        self.presenter = presenter
        if let initiallyOpen { presenter.openCard = initiallyOpen }
    }

    private var board: FeatureBoard? { presenter.board }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let error = presenter.error {
                Text(error).font(.wb(12.5)).foregroundStyle(WB.ink2).textSelection(.enabled)
                    .padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let board {
                if let id = presenter.openCard, let item = board.items.first(where: { $0.id == id }) {
                    WorkbenchCardPage(store: store, presenter: presenter, board: board, item: item, showFutureItem: showFutureItem, closePanel: close)
                        .id(item.id)
                } else if board.items.isEmpty {
                    emptyState
                } else {
                    ScrollViewReader { proxy in
                        ScrollView { list(board) }
                            .focusable(interactions: .activate).focused($listFocused).focusEffectDisabled()
                            .onMoveCommand { direction in
                                if AgentTestWorkbench.recording { AgentTestWorkbench.events.append("move \(direction)") }
                                moveKeyRow(direction == .up ? -1 : direction == .down ? 1 : 0, board: board, proxy: proxy)
                            }
                            .onKeyPress(.return) {
                                guard let id = presenter.returnFocus, board.items.contains(where: { $0.id == id }) else { return .ignored }
                                presenter.openCard = id
                                return .handled
                            }
                            // Back lands where you were: the card you came back from is in view.
                            .onAppear { if let id = presenter.returnFocus, board.items.contains(where: { $0.id == id }) { proxy.scrollTo(id, anchor: .center) } }
                            .accessibilityElement(children: .contain).accessibilityLabel("Forge cards")
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                                if AgentTestWorkbench.recording { AgentTestWorkbench.listFrame = frame }
                            }
                    }
                }
            } else { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(WB.surf)
        // Esc closes Workbench; ⌘[ goes back from a card, then closes from the list (WorkbenchKeys),
        // only in the window it's open in (PanelKeys).
        .background(PanelEscape(panel: "workbench") { event in WorkbenchKeys.handle(event, presenter: presenter, close: close) })
        .task(id: store.conversation.projectID) { presenter.refresh(store) }
        .onReceive(refreshTimer) { _ in presenter.refresh(store) }
        .onChange(of: listFocused) { _, focused in if AgentTestWorkbench.recording { AgentTestWorkbench.listFocused = focused; AgentTestWorkbench.events.append("listFocused \(focused)") } }
        .onChange(of: presenter.returnFocus) { _, id in if AgentTestWorkbench.recording { AgentTestWorkbench.events.append("highlight \(id ?? "-")") } }
        .onChange(of: presenter.openCard) { old, new in
            if AgentTestWorkbench.recording { AgentTestWorkbench.events.append("open \(new ?? "-")") }
            if presenter.sendNotice?.card != new { presenter.sendNotice = nil }
            // Back (⌘[) returns focus to the card's row.
            if new == nil, let old {
                presenter.returnFocus = old
                DispatchQueue.main.async { listFocused = true }
            } else if let new { presenter.returnFocus = new }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            WorkbenchAnvil().fill(WB.brand).frame(width: 20, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text("Forge").font(.wb(17, .semibold)).foregroundStyle(WB.ink)
                Text("Project work cards").font(.wb(12)).foregroundStyle(WB.ink2).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button { presenter.edit(.init(), store: store) } label: {
                Image(systemName: "plus").font(.system(size: 12, weight: .semibold)); Text("Add work")
            }.buttonStyle(WorkbenchButtonStyle(kind: .plain, small: true)).disabled(board == nil)
                .help("Add a card to this Project")
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 13, weight: .medium)).foregroundStyle(WB.ink2).frame(width: 26, height: 26).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Close Forge").help("Close Forge")
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    if AgentTestWorkbench.recording { AgentTestWorkbench.closeFrame = frame }
                }
        }
        .padding(.leading, 16).padding(.trailing, 12).padding(.top, 12).padding(.bottom, 10)
        .overlay(alignment: .bottom) { Rectangle().fill(WB.line).frame(height: 1) }
    }

    // MARK: List

    private func list(_ board: FeatureBoard) -> some View {
        let groups = board.drawerGroups
        let you = groups.active.filter(\.needsJason).count
        return VStack(alignment: .leading, spacing: 0) {
            if let next = presenter.nextBuild {
                ForgeNextBuildSection(store: store, presenter: presenter, summary: next)
                    .padding(.bottom, 14)
            }
            if you > 0 {
                // Plain ink, like Future's lines: no accent arrow or accent words (Polish 1).
                (Text("You’re up on \(you)").fontWeight(.semibold).foregroundColor(WB.ink) + Text(" · \(groups.active.count) active").foregroundColor(WB.ink2))
                    .font(.wb(13)).padding(.horizontal, 6).padding(.bottom, 10)
                    .accessibilityElement(children: .combine)
            }
            groupHeader("Active", count: groups.active.count, open: nil).padding(.top, 2)
            rows(groups.active, board: board)
            if !groups.parked.isEmpty {
                groupHeader("Parked", count: groups.parked.count, open: $presenter.parkedOpen).padding(.top, 14)
                if presenter.parkedOpen { rows(groups.parked, board: board) }
            }
            if !groups.installed.isEmpty {
                groupHeader("Installed", count: groups.installed.count, open: $presenter.installedOpen).padding(.top, 14)
                if presenter.installedOpen {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(groups.installed) { item in
                            Button { presenter.openCard = item.id } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(WB.ok)
                                    Text(item.title).font(.wb(13.5)).foregroundStyle(WB.ink2).multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).id(item.id)
                                .overlay { if listFocused && presenter.returnFocus == item.id { RoundedRectangle(cornerRadius: 6).strokeBorder(WB.focus, lineWidth: 2).padding(-3) } }
                                .accessibilityLabel(item.title + ", installed")
                        }
                    }.padding(.horizontal, 6)
                }
            }
        }
        .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 20)
        .coordinateSpace(.named(Self.listSpace))
    }

    /// Where a dragged card would land: the card in its own group whose place it takes.
    private func dropTarget(for source: String, at point: CGPoint, board: FeatureBoard) -> String? {
        WorkbenchListGeometry(frames: rowFrames).dropTarget(for: source, in: (board.drawerGroup(of: source) ?? []).map(\.id), at: point)
    }

    /// Drag a card more than 5 pt to move it; letting go over another card in the same group moves
    /// it to that card's place. A plain SwiftUI drag inside the list (no system drag session), so
    /// the card's own button stays the only thing a click can reach.
    private func rowDrag(_ id: String, board: FeatureBoard) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named(Self.listSpace))
            .updating($press) { value, state, _ in state = WorkbenchPress(id: id, location: value.location, dragging: true) }
            .onChanged { _ in if draggedID != id { draggedID = id } }
            .onEnded { value in
                if let target = dropTarget(for: id, at: value.location, board: board), target != id {
                    _ = reorder([board.projectID.uuidString + "/" + id], onto: target, board: board)
                }
                // The button may see the same release; it checks draggedID first.
                DispatchQueue.main.async { draggedID = nil }
            }
    }

    @ViewBuilder private func groupHeader(_ name: String, count: Int, open: Binding<Bool>?) -> some View {
        HStack(spacing: 6) {
            if let open {
                Button { withAnimation(.easeOut(duration: 0.15)) { open.wrappedValue.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(open.wrappedValue ? 90 : 0))
                        Text(name)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityValue(open.wrappedValue ? "Expanded" : "Collapsed")
            } else { Text(name) }
            Spacer()
            Text("\(count)")
        }
        .font(.wb(12.5, .medium)).foregroundStyle(WB.ink3)
        .padding(.horizontal, 6).padding(.bottom, 6)
    }

    private func rows(_ items: [FeatureItem], board: FeatureBoard) -> some View {
        let dragging = press?.dragging == true ? press : nil
        let target = dragging.flatMap { dropTarget(for: $0.id, at: $0.location, board: board) }
        let from = dragging.flatMap { press in items.firstIndex { $0.id == press.id } }
        return VStack(spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                WorkbenchRow(item: item, board: board, lifted: dragging?.id == item.id) {
                    guard draggedID == nil else { return }
                    presenter.openCard = item.id
                }
                    .simultaneousGesture(rowDrag(item.id, board: board))
                    .id(item.id)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.listSpace)) } action: { rowFrames[item.id] = $0 }
                    .onDisappear { rowFrames[item.id] = nil }
                    .overlay {
                        if listFocused && presenter.returnFocus == item.id {
                            RoundedRectangle(cornerRadius: 13).strokeBorder(WB.focus, lineWidth: 2).padding(-2).allowsHitTesting(false)
                        }
                    }
                    // Where the dragged card will land: a line above the card it passes going up,
                    // below it going down (it takes that card's place).
                    .overlay(alignment: from.map { $0 < index } == true ? .bottom : .top) {
                        if let target, target == item.id, target != dragging?.id {
                            Capsule().fill(WB.acc).frame(height: 3).offset(y: from.map { $0 < index } == true ? 5 : -5).allowsHitTesting(false)
                        }
                    }
            }
        }
    }

    private func keyboardOrder(_ board: FeatureBoard) -> [String] {
        let groups = board.drawerGroups
        return (groups.active + (presenter.parkedOpen ? groups.parked : []) + (presenter.installedOpen ? groups.installed : [])).map(\.id)
    }

    private func moveKeyRow(_ step: Int, board: FeatureBoard, proxy: ScrollViewProxy) {
        let order = keyboardOrder(board)
        guard step != 0, !order.isEmpty else { return }
        let index = presenter.returnFocus.flatMap { order.firstIndex(of: $0) }
        let next = index.map { min(max($0 + step, 0), order.count - 1) } ?? (step > 0 ? 0 : order.count - 1)
        presenter.returnFocus = order[next]
        proxy.scrollTo(order[next])
    }

    private func reorder(_ values: [String], onto target: String, board: FeatureBoard) -> Bool {
        guard let value = values.first, value.hasPrefix(board.projectID.uuidString + "/"),
              let source = value.split(separator: "/").last,
              let current = presenter.board, current.projectID == board.projectID,
              let service = store.featuresService(project: current.projectID, room: store.conversation.id) else { return false }
        do {
            presenter.board = try service.reorder(String(source), onto: target, expected: current.revision, roomID: store.conversation.id)
            presenter.error = nil
            return true
        } catch { presenter.error = error.localizedDescription; return false }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            WorkbenchAnvil().fill(WB.ink2).frame(width: 34, height: 27)
            Text("Nothing in Forge yet").font(.wb(15.5, .semibold)).foregroundStyle(WB.ink).padding(.top, 10).padding(.bottom, 4)
            Text("Add work with a clear brief and a way to know it’s right. Or right-click a message in a room and choose Save to Forge.")
                .font(.wb(14)).foregroundStyle(WB.ink2).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 12)
            Button { presenter.edit(.init(), store: store) } label: {
                Image(systemName: "plus").font(.system(size: 12, weight: .semibold)); Text("Add work")
            }.buttonStyle(WorkbenchButtonStyle(kind: .primary))
            Spacer(minLength: 0)
        }.padding(.horizontal, 18).padding(.vertical, 30).frame(maxWidth: .infinity)
    }
}

/// One button per card: title and priority, stage pips with whose turn it is, then Blocked.
/// Click and hover belong to the drawn card itself (its rounded shape), nothing else.
struct WorkbenchRow: View {
    let item: FeatureItem
    let board: FeatureBoard
    var lifted = false
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        let parked = item.isParked
        let blocked = !parked && !board.waitingReasons(for: item).isEmpty
        Button(action: open) { card(parked: parked, blocked: blocked) }
            .buttonStyle(.plain)
            .onHover { inside in
                hovered = inside
                if AgentTestWorkbench.recording { AgentTestWorkbench.hovered = inside ? item.id : (AgentTestWorkbench.hovered == item.id ? nil : AgentTestWorkbench.hovered) }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                if AgentTestWorkbench.recording { AgentTestWorkbench.rowFrames[item.id] = frame }
            }
            .onDisappear { if AgentTestWorkbench.recording { AgentTestWorkbench.rowFrames[item.id] = nil } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText(blocked: blocked))
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Opens the card")
            .accessibilityIdentifier("workbench.row." + item.id)
    }

    /// Calm rows, drawn like Future's (Polish 1): the same faint fill and Midnight-only edge,
    /// no accent tint or accent border for "You’re up". The one accent is a blocked card's edge.
    private func card(parked: Bool, blocked: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 8) {
                    Text(item.title).font(.wb(14.5, .medium)).foregroundStyle(parked ? WB.ink2 : WB.ink)
                        .lineLimit(2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    WorkbenchPriorityTag(priority: item.effectivePriority).padding(.top, 1)
                }
                HStack(spacing: 7) {
                    WorkbenchPips(stage: item.stageIndex, tint: WB.ink2)
                    if parked {
                        Text("Parked at " + FeatureItem.stageNames[item.stageIndex])
                    } else {
                        Text(FeatureItem.stageNames[item.stageIndex])
                        Text("·").accessibilityHidden(true)
                        WorkbenchUpLabel(item: item, avatar: 16, emphasize: false)
                    }
                }.font(.wb(12.5)).foregroundStyle(WB.ink2).lineLimit(1).padding(.top, 5)
                if blocked {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12))
                        Text("Blocked")
                    }.font(.wb(12.5)).foregroundStyle(WB.warn).padding(.top, 4)
                }
            }
            Image(systemName: "chevron.right").font(.system(size: 12, weight: .medium)).foregroundStyle(WB.ink3).frame(width: 14)
        }
        .padding(.leading, 12).padding(.trailing, 10).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(parked ? Color.clear : SilkwireTheme.tile(hovered ? 0.09 : 0.05)))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(blocked ? WB.warn.opacity(0.7) : parked ? WB.line : SilkwireTheme.midnightEdge, style: StrokeStyle(lineWidth: 1, dash: parked ? [4, 3] : []))
        }
        .opacity(lifted ? 0.45 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 8))
    }

    private func accessibilityText(blocked: Bool) -> String {
        var parts = [item.title]
        if item.effectivePriority != .normal { parts.append(item.effectivePriority.rawValue + " priority") }
        let stage = FeatureItem.stageNames[item.stageIndex]
        if item.isParked { parts.append("Parked at " + stage) }
        else if item.jasonIsUp && !item.needsJason { parts.append(stage); parts.append(item.nextStep) }
        else { parts.append(stage); parts.append(item.nextStep.hasPrefix("Waiting for") ? item.nextStep : WorkbenchUpLabel.text(item) + ", " + item.nextStep) }
        if blocked { parts.append("Blocked") }
        return parts.joined(separator: ", ")
    }
}

/// "Claude is up" with the teammate's avatar, or "You’re up" in the accent color.
struct WorkbenchUpLabel: View {
    let item: FeatureItem
    var avatar: CGFloat = 16
    var emphasize = true

    static func who(_ item: FeatureItem) -> String? {
        guard let up = item.upNext else { return nil }
        switch up {
        case "": return "Any teammate"
        case "reviewer": return "Reviewer"
        default: return WorkbenchDestination.name(up)
        }
    }
    static func text(_ item: FeatureItem) -> String {
        guard let who = who(item) else { return "You’re up" }
        return who == "Any teammate" ? "Any teammate can take it" : who + " is up"
    }

    var body: some View {
        if item.jasonIsUp && (emphasize || item.needsJason) {
            // The real next step, not just whose turn ("You’re up · Copy for CC1"). In the drawer's
            // rows (emphasize false) it is plain ink, never the accent (Polish 1).
            (Text("You’re up").fontWeight(.semibold) + Text(" · " + item.nextStep)).foregroundStyle(emphasize ? WB.acc : WB.ink)
        } else if item.jasonIsUp {
            // An unfinished idea nobody owns: its next step, quietly, without "You’re up".
            Text(item.nextStep).foregroundStyle(WB.ink2)
        } else if item.nextStep.hasPrefix("Waiting for") {
            HStack(spacing: 6) {
                if let up = item.upNext, !up.isEmpty, up != "reviewer" { WorkbenchAvatar(name: WorkbenchDestination.name(up), size: avatar) }
                Text(item.nextStep).foregroundStyle(WB.ink)
            }
        } else {
            HStack(spacing: 6) {
                if let up = item.upNext, !up.isEmpty, up != "reviewer" { WorkbenchAvatar(name: WorkbenchDestination.name(up), size: avatar) }
                Text(Self.text(item)).foregroundStyle(WB.ink)
            }
        }
    }
}

/// A drag on a Workbench card: the card and where the pointer is in the list's space.
struct WorkbenchPress: Equatable {
    let id: String
    let location: CGPoint
    let dragging: Bool
}

/// The drawer list's measured rows (each card's drawn frame in the list's space).
struct WorkbenchListGeometry {
    let frames: [String: CGRect]

    /// The card drawn under a point, among the given cards.
    func card(at point: CGPoint, among ids: [String]) -> String? {
        ids.first { frames[$0]?.contains(point) == true }
    }
    /// The card whose place a dragged card takes when let go at a point: above the first card means
    /// the first, below the last means the last, and each card owns half the gap below it.
    func dropTarget(for source: String, in group: [String], at point: CGPoint) -> String? {
        guard group.contains(source) else { return nil }
        let rows = group.compactMap { id in frames[id].map { (id, $0) } }.sorted { $0.1.minY < $1.1.minY }
        guard let first = rows.first else { return nil }
        if point.y < first.1.minY { return first.0 }
        return (rows.first { point.y <= $0.1.maxY + 3 } ?? rows.last)?.0
    }
}

/// Esc and ⌘[ while Workbench is open, read as the app receives them (before any view), so they
/// work whichever Workbench view holds the keyboard. `PanelKeys` delivers them, only to the window
/// Workbench is open in. Esc follows the rule every drawer shares (`PanelKeys.handle`: it closes
/// wherever the keyboard is); Workbench's own Edit sheet and large screenshot keep their Esc.
/// ⌘[ steps back from a card, or closes, and is never taken while typing in a text field.
@MainActor enum WorkbenchKeys {
    /// True when Workbench used the key.
    static func handle(_ event: NSEvent, presenter: WorkbenchPresenter, close: () -> Void) -> Bool {
        guard let window = event.window, window.attachedSheet == nil, presenter.editing == nil, presenter.lightbox == nil else { return false }
        if PanelKeys.isEsc(event) { return PanelKeys.handle(event, panel: "workbench", close: close) }
        if let text = window.firstResponder as? NSTextView, text.isEditable { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if flags == .command, event.charactersIgnoringModifiers == "[" {
            if AgentTestWorkbench.recording { AgentTestWorkbench.events.append("key cmd-[") }
            if presenter.openCard != nil { presenter.openCard = nil } else { close() }
            return true
        }
        return false
    }
}
