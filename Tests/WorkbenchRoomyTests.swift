import AppKit
import SwiftUI
import Foundation

// Workbench roomy (Nov 22): Workbench opens OVER the rooms, each card says where its prompt goes,
// and the main button follows it. The real window (ConversationView) is hosted offscreen; no
// provider is contacted and Jason's clipboard is never touched (a private pasteboard is used).
//
//   1. Opening the panel doesn't change the room's width (default and narrow windows).
//   2. A draft and the room's scroll spot survive open and close.
//   3. "Send to Claude's room" fills that room's composer, unsent, and never overwrites a draft.
//      Only Send in the composer starts the request, and that request is linked to the card.
//   4. "Copy prompt for CC1" copies and changes nothing on the card.
//   5. "You're up" names the real next step.
//   6. An 8,000-character brief saves and reads back.
//   Round 2 (Nov 22):
//   7. One-word buttons (Approve, Copy, Send) with a note saying what Send does and where; the
//      "You're up" line uses the same words.
//   8. After Send, the destination composer is fully in view (its whole column) and focused.
//   9. The card's link to the unsent draft survives quit and reopen; Jason's Send links it once.
//  10. A cleared or replaced prompt drops the link for good, even across a relaunch.
//  11. Send checks the room's real editor: letters typed a moment ago are never overwritten.
// SILKWIRE_WORKBENCH_ROOMY_SHOTS=<folder> receives the screenshots.

/// Connects to nothing real. Records every send; a send is accepted and answered with a short
/// synthetic reply, so the room settles as it does after a real request.
@MainActor private final class RecordingTransport: NativeAgentTransport {
    static var sent: [(agent: String, text: String)] = []
    let agent: String
    init(agent: String) { self.agent = agent }
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-workbench-roomy-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.sent.append((agent, text))
        eventHandler?(.delta("Synthetic reply."))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

/// An offscreen window that says it is the key window, so focus behaves as in Jason's window.
private final class KeyTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct WorkbenchRoomyTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        var failures = 0, passes = 0
        func check(_ ok: Bool, _ name: String) {
            if ok { passes += 1; print("PASS " + name) } else { failures += 1; print("FAIL " + name) }
        }
        let files = FileManager.default
        // Each launch's library sits in one temporary folder, removed at the end.
        let base = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("WorkbenchRoomy-" + UUID().uuidString)
        let root = base.appendingPathComponent("launch-1")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_WORKBENCH_ROOMY_SHOTS"]

        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
        let filler = String(repeating: "Enough words to wrap onto a second line in a medium room. ", count: 2)
        let authors = ["Jason", "Claude", "Codex"]
        for index in 0..<60 {
            let author: String = authors[index % 3]
            let when = Date(timeIntervalSinceNow: Double(index - 200) * 60)
            team.messages.append(Message(author: author, text: "Message \(index + 1) in the team room. " + filler,
                                         state: author == "Jason" ? "sent" : "completed", createdAt: when))
        }
        team.draft = "Half-written note to the team — keep me."
        var claudeRoom = Conversation(); claudeRoom.projectID = project.id; claudeRoom.title = "Claude · one on one"
        claudeRoom.focusedAgent = "claude"; claudeRoom.recipient = "claude"; claudeRoom.roomMembers = ["claude"]
        var codexRoom = Conversation(); codexRoom.projectID = project.id; codexRoom.title = "Codex · one on one"
        codexRoom.focusedAgent = "codex"; codexRoom.recipient = "codex"; codexRoom.roomMembers = ["codex"]
        codexRoom.draft = "Codex, about the Stop button — still thinking."
        var eveRoom = Conversation(); eveRoom.projectID = project.id; eveRoom.title = "Eve · one on one"
        eveRoom.focusedAgent = "eve"; eveRoom.recipient = "eve"; eveRoom.roomMembers = ["eve"]
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, claudeRoom, codexRoom, eveRoom], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        // The library this "process" has open. Quit and reopen = the saved library opened by a fresh store.
        var library = root
        func openLibrary() -> ConversationStore {
            let env = WorkspaceEnvironment(staging: true, library: library)
            return ConversationStore(directory: library, transportFactory: { agent, _ in RecordingTransport(agent: agent) }, environment: env, workspaceSandbox: env, sqlite: false)
        }
        var store = openLibrary()
        defer { store.shutdown() }
        let defaults = SilkwireDefaults.store
        let deckKey = "silo.deck.v1", widthKey = "room.width.v1", panelKey = WorkbenchLayout.widthKey
        let saved = [deckKey, widthKey, panelKey, ThemeChoice.storageKey].map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: deckKey)
        defaults.set(600.0, forKey: widthKey)
        defaults.removeObject(forKey: panelKey) // the default panel width
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)

        let brief = """
        Workbench opens over the chat as its own panel. It never squeezes the rooms: the room underneath keeps its width, its scroll spot and its draft, and closing the panel puts Jason back exactly where he was.

        The panel's default width is comfortable for reading a full prompt, about seventy-five characters a line. Drag its left edge to make it wider or narrower; the width is remembered between launches.

        Each card says where its prompt goes. Send to names a teammate (Claude, Codex, Eve, Grok, Hedy) or an outside builder (CC1, CC2, Outside Codex, Claude.app), separate from who wrote the brief.

        The main button follows Send to. For a teammate it opens their room with the prompt in the composer, unsent, and never over a draft already there. For an outside builder it copies the prompt. Neither one marks work as started.
        """
        var file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        func card(_ id: String, _ title: String, _ status: FeatureStatus, owner: String? = nil, sendTo: String? = nil, reviewer: String? = nil, text: String? = nil) -> FeatureItem {
            var item = FeatureItem(id: id, title: title, description: text ?? "Synthetic card for the roomy test.", acceptanceCriteria: ["The room keeps its width", "The draft survives"],
                                   status: status, owner: owner, priority: .normal, originRoomID: team.id)
            item.sendTo = sendTo; item.reviewer = reviewer
            return item
        }
        _ = try file.update { board in
            board.items = [card("F000001", "Make Workbench roomier", .proposed, sendTo: "claude", text: brief),
                           card("F000002", "Status line words", .ready, sendTo: "cc1"),
                           card("F000003", "Stop button keeps the draft", .ready, owner: "codex"),
                           card("F000004", "Onboarding polish", .review, owner: "claude", reviewer: "eve"),
                           card("F000005", "An idea without a brief", .proposed, text: ""),
                           card("F000006", "Narrow window send", .ready, sendTo: "eve"),
                           card("F000007", "Cleared before Send", .ready, sendTo: "claude"),
                           card("F000008", "Replaced before Send", .ready, sendTo: "claude")]
            board.nextID = 9; board.revision = 1
        }
        let presenter = WorkbenchPresenter.shared
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("app.silkwire.tests.workbench-roomy." + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        presenter.pasteboard = pasteboard
        presenter.refresh(store)
        AgentTestWorkbench.recording = true
        func item(_ id: String) -> FeatureItem { presenter.board!.items.first { $0.id == id }! }

        // MARK: 5. "You're up" names the real next step
        check(item("F000001").jasonIsUp && item("F000001").nextStep == "Approve", "a finished brief: You’re up · Approve (\(item("F000001").nextStep))")
        check(item("F000002").jasonIsUp && item("F000002").nextStep == "Copy for CC1" && item("F000002").sendLabel == "Copy",
              "Send to CC1: the button says Copy and You’re up · Copy for CC1 (\(item("F000002").sendLabel ?? "none") · \(item("F000002").nextStep))")
        check(item("F000002").sendNote == "Copies the prompt for CC1. Nothing on this card changes.", "Copy’s note: \(item("F000002").sendNote ?? "none")")
        check(item("F000003").jasonIsUp && item("F000003").nextStep == "Send to Codex" && item("F000003").sendLabel == "Send",
              "assigned to Codex, not sent yet: the button says Send and You’re up · Send to Codex (\(item("F000003").nextStep))")
        check(item("F000003").sendNote == "Opens a draft in Codex’s room. Nothing is sent yet.", "Send’s note names the room and says nothing is sent: \(item("F000003").sendNote ?? "none")")
        check(item("F000001").sendNote == "Opens a draft in Claude’s room. Nothing is sent yet.", "Send to Claude’s note: \(item("F000001").sendNote ?? "none")")
        var unrouted = item("F000005"); unrouted.sendTo = nil
        check(unrouted.sendLabel == nil && unrouted.sendNote == nil, "no Send to: no main button or note (the card offers plain Copy)")
        check(presenter.board!.items.compactMap(\.sendLabel).allSatisfy { ["Send", "Copy"].contains($0) }, "every main button is one word")
        // Eve's name comes from this Mac's OpenClaw setup ("Eve" on Jason's; this fixture has none).
        let eve = WorkbenchDestination.name("eve")
        check(!item("F000004").jasonIsUp && item("F000004").nextStep == "Waiting for " + eve + "’s review", "at Review with Eve reviewing: Waiting for \(eve)’s review (\(item("F000004").nextStep))")
        check(item("F000005").nextStep == "Write the brief", "no brief yet: Write the brief (\(item("F000005").nextStep))")
        check(!presenter.board!.items.contains { $0.nextStep == "Refine the brief" || $0.nextStep.contains("Set it Ready") || $0.nextStep.contains("prompt for") },
              "no card says Refine the brief, Set it Ready or Copy prompt for")

        // MARK: 10. What becomes of a prompt waiting in a composer (the rule, on saved rooms)
        do {
            let placedAt = Date()
            let waiting = WorkbenchPendingPrompt(projectID: project.id, roomID: claudeRoom.id, cardID: "F000001", to: "claude", version: 1,
                                                 prompt: "Build it.\n\nWorkbench card F000001 · brief v1", title: "Make Workbench roomier", at: placedAt)
            var room = claudeRoom; room.draft = waiting.prompt
            check(waiting.outcome(in: room) == .wait, "rule: the prompt still in the composer keeps the link")
            room.draft = "Build it, and also the sidebar.\n\nWorkbench card F000001 · brief v1"
            check(waiting.outcome(in: room) == .wait, "rule: edited around but still carrying the card line, the link stays")
            check(waiting.marker == "Forge card F000001 · brief v1", "rule: new prompts end with the Forge card line")
            room.draft = "Also the sidebar.\n\nForge card F000001 · brief v1"
            check(waiting.outcome(in: room) == .wait, "rule: the Forge line keeps the link too (the cases above use the line older builds wrote)")
            room.draft = ""
            if case .drop = waiting.outcome(in: room) { check(true, "rule: a cleared composer drops the link") } else { check(false, "rule: a cleared composer drops the link") }
            room.draft = "Lunch order for Friday."
            if case .drop = waiting.outcome(in: room) { check(true, "rule: unrelated text in the composer drops the link") } else { check(false, "rule: unrelated text drops the link") }
            room.draft = ""
            var mine = Message(author: "Jason", text: waiting.prompt, state: "sending", createdAt: placedAt.addingTimeInterval(1))
            room.messages = [mine]
            check(waiting.outcome(in: room) == .wait, "rule: on its way (sending), wait")
            mine.state = "sent"; room.messages = [mine]
            check(waiting.outcome(in: room) == .link(mine.id), "rule: Jason’s Send delivered it: link that message")
            let other = Message(author: "Jason", text: "Lunch order for Friday.", state: "sent", createdAt: placedAt.addingTimeInterval(1))
            room.messages = [other, mine]
            if case .drop = waiting.outcome(in: room) { check(true, "rule: something else sent first drops the link, even if the prompt follows") } else { check(false, "rule: something else sent first drops the link") }
            let earlier = Message(author: "Jason", text: "Before the prompt.", state: "sent", createdAt: placedAt.addingTimeInterval(-0.2))
            room.messages = [earlier, mine]
            check(waiting.outcome(in: room) == .link(mine.id), "rule: a message from before the prompt was placed doesn’t count")
            var failed = mine; failed.state = "failed"
            room.messages = [failed]; room.draft = waiting.prompt
            check(waiting.outcome(in: room) == .wait, "rule: a failed send that came back to the composer keeps waiting")
            room.archived = true
            if case .drop = waiting.outcome(in: room) { check(true, "rule: an archived room drops the link") } else { check(false, "rule: an archived room drops the link") }
            let file = WorkbenchPendingFile(library: base.appendingPathComponent("rule-check"))
            try file.write([waiting])
            check((try file.read()) == [waiting], "the waiting list saves and reads back exactly (dates to the fraction of a second)")
        } catch { check(false, "the waiting-prompt rule: \(error.localizedDescription)") }

        // MARK: 6. An 8,000-character brief saves
        guard let service = store.featuresService(project: project.id, room: team.id) else { throw nativeFailure("Workbench service unavailable") }
        let long = String((String(repeating: "Plain words, one idea per paragraph. Résumé café naïve. ", count: 200) + String(repeating: "x", count: 10_000)).prefix(8_000))
        var big = FeatureItem(); big.title = "A long brief"; big.description = long; big.acceptanceCriteria = ["It saves"]
        do {
            let board = try service.save(.init(expectedRevision: presenter.board!.revision, item: big, reason: "Long brief"), actor: "Jason", roomID: team.id)
            let reread = try FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id).read()
            let savedCard = reread.items.first { $0.title == "A long brief" }
            check(long.count == 8_000 && savedCard?.description == long, "an 8,000-character brief saves and reads back exactly (\(savedCard?.description.count ?? 0) characters)")
            var longer = savedCard!; longer.description = String(repeating: "é", count: 10_000)
            let after = try service.save(.init(expectedRevision: board.revision, item: longer, reason: "Longer"), actor: "Jason", roomID: team.id)
            check(after.items.first { $0.id == longer.id }?.description.count == 10_000, "a 10,000-character brief (two bytes each) saves")
            var tooLong = longer; tooLong.description += "é"
            do { _ = try service.save(.init(expectedRevision: after.revision, item: tooLong, reason: "Too long"), actor: "Jason", roomID: team.id); check(false, "10,001 characters is refused") }
            catch { check(error.localizedDescription.contains("10,000"), "10,001 characters is refused and names the limit: \(error.localizedDescription)") }
        } catch { check(false, "an 8,000-character brief saves: \(error.localizedDescription)") }
        presenter.refresh(store)

        // Send to: only Jason sets it, only real places, and Silkwire alone records sent prompts.
        do {
            var teammate = item("F000005"); teammate.sendTo = "claude"
            _ = try service.save(.init(expectedRevision: presenter.board!.revision, item: teammate, reason: "Route"), actor: "claude", roomID: team.id)
            check(false, "a teammate can't set Send to")
        } catch { check(error.localizedDescription.contains("Only " + UserIdentity.prompt + " chooses where the prompt goes"), "a teammate can't set Send to: \(error.localizedDescription)") }
        do {
            var nowhere = item("F000005"); nowhere.sendTo = "nobody"
            _ = try service.save(.init(expectedRevision: presenter.board!.revision, item: nowhere, reason: "Route"), actor: "Jason", roomID: team.id)
            check(false, "Send to refuses an unknown place")
        } catch { check(error.localizedDescription.contains("Send to “nobody”"), "Send to refuses an unknown place: \(error.localizedDescription)") }
        for outside in WorkbenchDestination.outside {
            var routed = item("F000005"); routed.sendTo = outside.id
            let ok = (try? service.save(.init(expectedRevision: presenter.board!.revision, item: routed, reason: "Route"), actor: "Jason", roomID: team.id)) != nil
            presenter.refresh(store)
            check(ok && item("F000005").sendTo == outside.id, "Send to \(outside.name) saves")
        }

        // MARK: 4. Copy doesn't start work
        let beforeCopy = try file.read()
        presenter.send(item("F000002"), store: store)
        let afterCopy = try file.read()
        check(pasteboard.string(forType: .string) == item("F000002").prompt, "Copy (for CC1) puts the card's prompt on the pasteboard")
        check(afterCopy == beforeCopy && afterCopy.items.first { $0.id == "F000002" }?.status == .ready && afterCopy.items.first { $0.id == "F000002" }?.buildStart == nil,
              "copying changes nothing on the board (revision \(beforeCopy.revision) → \(afterCopy.revision)), the card stays Ready with no build started")
        check(store.conversation.id == team.id && RecordingTransport.sent.isEmpty, "copying opens no room and sends nothing")

        // MARK: The window
        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is KeyTestWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func capture(_ host: NSView, _ name: String) {
            guard let shots, let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
            try? files.createDirectory(atPath: shots, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: shots).appendingPathComponent(name + ".png"))
        }
        func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
        }
        func run(_ label: String, width: CGFloat, height: CGFloat, body: (KeyTestWindow, NSHostingView<AnyView>) throws -> Void) throws {
            AlexandriaState.initialDrawer = nil
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = KeyTestWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
            guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Test window must stay off screen") }
            print("— \(label)")
            try body(window, host)
        }
        func setWorkbench(_ open: Bool) { AgentTestWorkbench.library?.setDrawer(.workbench, open: open); pump(0.8) }
        /// The room transcripts (as the agent-test session finds them: scrollable, not a text field,
        /// right of the sidebar), measured while Workbench is closed.
        func transcripts(_ host: NSView) -> [NSScrollView] {
            views(NSScrollView.self, in: host).filter {
                !$0.isHiddenOrHasHiddenAncestor && !($0.documentView is NSTextView) && ($0.documentView?.bounds.height ?? 0) > $0.contentSize.height
                    && $0.convert($0.bounds, to: host).minX >= WorkbenchLayout.sidebarWidth - 1
            }
        }
        func roomScrolls(_ host: NSView) -> [NSPoint] { transcripts(host).map { $0.contentView.bounds.origin } }

        // MARK: 1 and 2. The room's width, scroll spot and draft, at default and narrow sizes
        for (size, width, height) in [("default", 1440.0, 900.0), ("narrow", 1000.0, 700.0)] as [(String, CGFloat, CGFloat)] {
            try run("\(size) window \(Int(width))×\(Int(height))", width: width, height: height) { window, host in
                let closedWidth = AgentTestWorkbench.roomWidth, closedArea = AgentTestWorkbench.roomArea
                let sidebar = store.preferences.sidebarVisible
                // Scroll the room partway up, so "the same spot" means something.
                for scroll in transcripts(host) {
                    let room = (scroll.documentView?.bounds.height ?? 0) - scroll.contentSize.height
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: (room * 0.4).rounded()))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
                pump(0.8)
                let scrollsBefore = roomScrolls(host)
                let composerBefore = views(NSTextView.self, in: host).map(\.string).first { $0.contains("Half-written") }
                capture(host, "\(size)-1-closed")
                setWorkbench(true)
                capture(host, "\(size)-2-open-list")
                let openWidth = AgentTestWorkbench.roomWidth, openArea = AgentTestWorkbench.roomArea
                print("  room \(Int(closedWidth)) pt in \(Int(closedArea)) pt closed · \(Int(openWidth)) pt in \(Int(openArea)) pt open · panel \(Int(AgentTestWorkbench.panelWidth)) pt")
                check(closedWidth > 0 && openWidth == closedWidth && openArea == closedArea,
                      "\(size): opening Workbench leaves the room \(Int(closedWidth)) pt wide in the same \(Int(closedArea)) pt area (open: \(Int(openWidth)) in \(Int(openArea)))")
                check(store.preferences.sidebarVisible == sidebar, "\(size): the sidebar stays as it was")
                check(AgentTestWorkbench.panelWidth >= 380 && AgentTestWorkbench.panelWidth <= closedArea - WorkbenchLayout.roomPeek + 1,
                      "\(size): the panel is \(Int(AgentTestWorkbench.panelWidth)) pt wide, over the room")
                presenter.openCard = "F000001"; pump(0.8)
                capture(host, "\(size)-3-open-card")
                check(AgentTestWorkbench.roomWidth == closedWidth, "\(size): an open card doesn't change the room width either")
                presenter.openCard = nil; pump(0.4)
                setWorkbench(false)
                capture(host, "\(size)-4-closed-again")
                let scrollsAfter = roomScrolls(host)
                print("  room scroll views: before \(scrollsBefore) · after \(scrollsAfter)")
                check(!scrollsBefore.isEmpty && scrollsAfter == scrollsBefore, "\(size): closing returns to the same scroll spot (\(scrollsBefore.map { Int($0.y) }) → \(scrollsAfter.map { Int($0.y) }))")
                check(store.conversation.id == team.id && store.conversation.draft == "Half-written note to the team — keep me.", "\(size): the same room is open with its draft intact")
                let composerAfter = views(NSTextView.self, in: host).map(\.string).first { $0.contains("Half-written") }
                check(composerBefore != nil && composerAfter == composerBefore, "\(size): the composer still shows the draft")
                check(AgentTestWorkbench.roomWidth == closedWidth, "\(size): after closing the room is still \(Int(closedWidth)) pt")
            }
        }

        /// The destination's composer, and its whole column, inside the visible deck, and focused.
        func revealed(_ room: UUID, _ label: String, window: NSWindow) {
            guard let field = ComposerFocus.field(for: room, in: window), let box = field.enclosingScrollView else {
                check(false, "\(label): the destination composer is on screen"); return
            }
            var ancestor = box.superview, deck: NSScrollView?
            while let view = ancestor { if let scroll = view as? NSScrollView { deck = scroll; break }; ancestor = view.superview }
            guard let deck else { check(false, "\(label): the rooms' deck is found"); return }
            let frame = box.convert(box.bounds, to: deck)
            let inset = max(0, (AgentTestWorkbench.roomWidth - frame.width) / 2)
            let column = frame.insetBy(dx: -inset, dy: 0)
            // The deck runs under the sidebar; the part right of it (the room area) is what shows.
            let shown = deck.bounds.width, visible = max(0, shown - AgentTestWorkbench.roomArea)
            print("  \(label): room area \(Int(AgentTestWorkbench.roomArea)) pt, \(AgentTestWorkbench.roomColumns) columns · deck \(Int(shown)) pt wide, scrolled \(Int(deck.contentView.bounds.minX)) of \(Int(deck.documentView?.bounds.width ?? 0)) · composer \(Int(frame.minX))–\(Int(frame.maxX)) · column ≈ \(Int(column.minX))–\(Int(column.maxX)) (\(Int(AgentTestWorkbench.roomWidth)) pt)")
            check(frame.minX >= visible && frame.maxX <= shown, "\(label): the composer is fully in view (\(Int(frame.minX))–\(Int(frame.maxX)) within \(Int(visible))–\(Int(shown)) pt)")
            check(column.minX >= visible - 0.5 && column.maxX <= shown + 0.5, "\(label): its whole column is in view, nothing cut off at either side (\(Int(column.minX))–\(Int(column.maxX)))")
            check(ComposerFocus.focusedRoom(in: window) == room && window.firstResponder === field, "\(label): the keyboard is in that composer")
        }

        // MARK: 3. Send to a teammate's room
        try run("Send to", width: 1440, height: 900) { window, host in
            setWorkbench(true)
            // A teammate whose room already has a draft: the draft is kept, nothing is added.
            presenter.openCard = "F000003"; pump(0.5)
            presenter.send(item("F000003"), store: store); pump(1.0)
            check(store.conversation.id == codexRoom.id && store.conversation.draft == "Codex, about the Stop button — still thinking.",
                  "Send to Codex’s room opens it and keeps the draft already there (\(store.conversation.draft.prefix(40)))")
            check(presenter.sendNotice?.warning == true && presenter.sendNotice?.text.contains("already has a draft") == true, "the card says the draft was kept: \(presenter.sendNotice?.text ?? "none")")
            check(presenter.composerReveal?.room == codexRoom.id && presenter.composerReveal?.focus == false,
                  "with the draft kept, Codex’s room is scrolled into view but the keyboard stays in Workbench (the panel stays open)")
            capture(host, "send-1-draft-kept")
            // Claude's room is empty: the prompt goes into its composer, unsent.
            check(store.selectConversation(team.id), "back to the team room"); pump(1.0)
            let boardBefore = try file.read()
            presenter.openCard = "F000001"; pump(0.5)
            let placed = presenter.send(item("F000001"), store: store); pump(0.5)
            check(placed, "the prompt is placed, so the card's button closes the panel to show the composer")
            setWorkbench(false); pump(1.0)
            revealed(claudeRoom.id, "default, Claude", window: window)
            let prompt = WorkbenchPresenter.composerPrompt(item("F000001"))
            check(store.conversation.id == claudeRoom.id, "Send to Claude’s room opens Claude’s room")
            check(store.conversation.draft == prompt && prompt.hasPrefix(item("F000001").prompt) && prompt.hasSuffix("Forge card F000001 · brief v1"),
                  "Claude’s composer holds the card’s prompt, ending with the card it came from")
            check(store.savedConversation(team.id)?.draft == "Half-written note to the team — keep me." && store.savedConversation(codexRoom.id)?.draft == "Codex, about the Stop button — still thinking.",
                  "no other room's draft changed")
            check(views(NSTextView.self, in: host).contains { $0.string == prompt }, "the composer on screen shows the prompt")
            pump(1.0)
            check(RecordingTransport.sent.isEmpty && !store.conversation.messages.contains { $0.author == "Jason" }, "nothing was sent")
            let boardAfter = try file.read()
            check(boardAfter == boardBefore, "opening the room changed nothing on the board (revision \(boardBefore.revision) → \(boardAfter.revision))")
            check(item("F000001").status == .proposed && item("F000001").buildStart == nil && item("F000001").sentPrompts == nil, "the card isn't marked started")
            capture(host, "send-2-prompt-in-claude-composer")
            check(AgentTestWorkbench.library?.featuresOpen == false, "Workbench is closed and Claude’s composer is in view")
            // A second click doesn't add a second copy.
            presenter.send(item("F000001"), store: store); pump(0.5)
            check(store.conversation.draft == prompt, "clicking again leaves one copy of the prompt")

            check(presenter.pendingPrompt(for: "F000001")?.roomID == claudeRoom.id, "the card is linked to the unsent draft in Claude’s room")
            check(presenter.composerReveal?.room == claudeRoom.id, "Send asked the window to show Claude’s composer")
        }

        // MARK: 9. Quit and reopen with the prompt still unsent
        let prompt1 = WorkbenchPresenter.composerPrompt(item("F000001"))
        var pendingFile = WorkbenchPendingFile(library: root)
        check((try? pendingFile.read())?.contains { $0.cardID == "F000001" && $0.roomID == claudeRoom.id && $0.version == 1 } == true,
              "the link is saved in the library (Features/\(WorkbenchPendingFile.name)), not on the board")
        var launches = 1
        /// Quit: the store shuts down and its last save finishes. Reopen: a fresh store opens the
        /// saved library and Workbench reads its saved list, as a new process would. (The old test
        /// store stays referenced by the closed window's views and keeps its library lock, as a
        /// running app would, so the saved files are reopened from a copy made after the quit.)
        func relaunch(_ label: String) throws {
            store.composerFlush = nil; store.paneComposerFlush = nil
            store.shutdown()
            var durable: Bool?
            let quitting = store
            Task { @MainActor in durable = await quitting.saveDurably() }
            for _ in 0..<200 where durable == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            guard durable == true else { throw nativeFailure("The library didn't finish saving before the quit") }
            launches += 1
            let next = base.appendingPathComponent("launch-\(launches)")
            try files.copyItem(at: library, to: next)
            library = next
            file = FeatureBoardFile(root: next.appendingPathComponent("Features"), projectID: project.id)
            pendingFile = WorkbenchPendingFile(library: next)
            store = openLibrary()
            guard store.storageError == nil else { throw nativeFailure("Reopened library: " + (store.storageError ?? "")) }
            presenter.reloadPending(store) // a new process reads the saved list
            presenter.sendNotice = nil; presenter.composerReveal = nil // and remembers nothing else
            print("— relaunch \(launches): \(label)")
        }
        try relaunch("prompt waiting in Claude’s composer")
        check(store.savedConversation(claudeRoom.id)?.draft == prompt1, "after reopening, Claude’s draft is still the unsent prompt")
        check(presenter.pendingPrompt(for: "F000001")?.roomID == claudeRoom.id, "after reopening, the card is still linked to that draft")
        presenter.refresh(store)
        check(presenter.pendingPrompt(for: "F000001") != nil && item("F000001").sentPrompts == nil && RecordingTransport.sent.isEmpty,
              "after reopening, nothing has been sent and the card isn’t marked sent")

        /// Waits for this room's seat (synthetic) and sends the room's draft, as Jason's Send does.
        func sendDraft(in room: UUID, _ pump: (Double) -> Void) {
            if store.conversation.id != room { _ = store.selectConversation(room) }
            let agent = store.conversation.focusedAgent ?? ""
            // A reopened library starts disconnected until Jason connects the room (its Connect button).
            if store.seats[agent]?.state != "connected" { store.connect() }
            for _ in 0..<60 where store.seats[agent]?.state != "connected" || !store.canSend { pump(0.25) }
            print("  send in \(store.conversation.title): seat \(store.seats[agent]?.state ?? "none") · canSend \(store.canSend) · status \(store.status) · draft \(store.conversation.draft.prefix(24))…")
            let before = store.conversation.messages.count { $0.author == "Jason" && $0.state == "sent" }
            store.send()
            for _ in 0..<60 where store.conversation.messages.count(where: { $0.author == "Jason" && $0.state == "sent" }) == before { pump(0.25) }
        }
        func pumpHeadless(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

        try run("After reopening", width: 1440, height: 900) { window, host in
            setWorkbench(true); presenter.openCard = "F000001"; pump(0.8)
            capture(host, "reopen-1-card-draft-waiting")
            setWorkbench(false)
            check(store.conversation.id == claudeRoom.id || store.selectConversation(claudeRoom.id), "Claude’s room is open"); pump(0.8)
            check(views(NSTextView.self, in: host).contains { $0.string == prompt1 }, "Claude’s composer on screen still shows the prompt")
            // Only Jason's Send starts the request, and it's linked to the card, once.
            sendDraft(in: claudeRoom.id, pump)
            for _ in 0..<12 { pump(0.25); presenter.refresh(store) }
            let sent = store.conversation.messages.last { $0.author == "Jason" }
            print("  sent: \(RecordingTransport.sent.map { "\($0.agent): \($0.text.prefix(30))…" }) · message state \(sent?.state ?? "none")")
            check(RecordingTransport.sent.count == 1 && RecordingTransport.sent[0].agent == "claude" && RecordingTransport.sent[0].text.contains("Forge card F000001"),
                  "Send in the composer sends the prompt to Claude, once")
            let link = item("F000001").sentPrompts?.last
            check(item("F000001").sentPrompts?.count == 1 && link?.roomID == claudeRoom.id && link?.messageID == sent?.id && link?.to == "claude" && link?.version == 1,
                  "after reopening, the request is linked to the card exactly once (room, message \(sent?.id.uuidString.prefix(8) ?? "none"), v1)")
            let handoffs = (try file.read()).changes.filter { $0.reason == "Sent the prompt to Claude’s room" }
            check(handoffs.count == 1 && handoffs[0].requestID == sent?.id && handoffs[0].actor == "Jason", "the card's history shows the handoff once, with the message (\(handoffs.count))")
            check(presenter.pendingPrompt(for: "F000001") == nil && (try? pendingFile.read())?.contains { $0.cardID == "F000001" } == false, "the waiting link is cleared once it’s linked")
            check(item("F000001").status == .proposed, "sending doesn't move the stage by itself")
            setWorkbench(true); presenter.openCard = "F000001"; pump(0.8)
            capture(host, "reopen-2-sent-once")
            setWorkbench(false)

            // MARK: 11. Send checks the real editor
            // Letters typed a moment ago are only in the editor (committed to the draft after a short pause).
            func type(_ text: String, in room: UUID) -> AttachmentTextView? {
                guard let field = ComposerFocus.field(for: room, in: window) else { return nil }
                window.makeFirstResponder(field)
                field.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                return field
            }
            let sentBefore = RecordingTransport.sent.count
            check(store.conversation.id == claudeRoom.id && store.conversation.draft.isEmpty, "Claude’s composer is empty after Send")
            if let field = type("Hel", in: claudeRoom.id) {
                let uncommitted = store.conversation.draft.isEmpty
                let placed = presenter.send(item("F000001"), store: store) // at once, before the pause commits the letters
                check(uncommitted, "the letters were still only in the editor when Send was used")
                check(!placed && presenter.sendNotice?.warning == true && presenter.sendNotice?.text.contains("already has a draft") == true,
                      "Send sees the letters in the real editor and keeps them: \(presenter.sendNotice?.text ?? "none")")
                check(field.string == "Hel" && store.conversation.draft == "Hel", "the editor and the draft both say “Hel” (editor “\(field.string)”, draft “\(store.conversation.draft)”)")
                check(presenter.pendingPrompt(for: "F000001") == nil, "nothing is linked to that draft")
                pump(0.8)
                revealed(claudeRoom.id, "draft kept, Claude", window: window) // shown; the keyboard was already there
                check(field.string == "Hel", "still “Hel” once the window has settled")
                capture(host, "editor-1-typed-letters-kept")
            } else { check(false, "Claude’s composer is on screen to type in") }
            // The same with the store's flush out of the picture: the editor itself is checked.
            store.setDraft("", for: claudeRoom.id); pump(0.6)
            let flush = store.composerFlush; store.composerFlush = nil
            if let field = type("Hi", in: claudeRoom.id) {
                let placed = presenter.send(item("F000001"), store: store)
                check(!placed && field.string == "Hi", "with nothing flushed, the editor’s own text still stops Send (editor “\(field.string)”)")
            } else { check(false, "Claude’s composer is on screen (second check)") }
            store.composerFlush = flush; pump(0.6)
            check(store.conversation.draft == "Hi", "the letters reach the draft untouched")
            // A room beside the open one: its own editor.
            store.setDraft("", for: claudeRoom.id); pump(0.4)
            check(store.selectConversation(team.id), "back to the team room, Claude’s room beside it"); pump(1.0)
            if let field = type("Yo", in: claudeRoom.id) {
                let placed = presenter.send(item("F000001"), store: store)
                check(!placed && field.string == "Yo" && store.savedConversation(claudeRoom.id)?.draft == "Yo",
                      "in a column beside the open room, typed letters are kept too (draft “\(store.savedConversation(claudeRoom.id)?.draft ?? "")”)")
            } else { check(false, "Claude’s column composer is on screen") }
            pump(1.0); presenter.refresh(store)
            check(RecordingTransport.sent.count == sentBefore && item("F000001").sentPrompts?.count == 1 && presenter.pendingPrompt(for: "F000001") == nil,
                  "nothing was sent or linked by any of these")
            store.setDraft("", for: claudeRoom.id); pump(0.4)
        }

        // MARK: 8 and 10. Narrow window: the composer in view; a cleared prompt never links
        try run("Narrow window send", width: 1000, height: 700) { window, host in
            check(store.conversation.id == team.id || store.selectConversation(team.id), "the team room is open"); pump(0.6)
            setWorkbench(true); presenter.openCard = "F000006"; pump(0.6)
            capture(host, "narrow-send-1-card")
            let placed = presenter.send(item("F000006"), store: store)
            if placed { setWorkbench(false) } // the card's Send closes the panel
            pump(1.2)
            check(placed && store.conversation.id == eveRoom.id, "Send opens Eve’s room in a narrow window")
            revealed(eveRoom.id, "narrow, Eve", window: window)
            capture(host, "narrow-send-2-eve-composer-in-view")

            // Cleared in the real editor: the link goes, and even the same words sent later don't link.
            let placedClaude = presenter.send(item("F000007"), store: store); if placedClaude { setWorkbench(false) }
            pump(1.2)
            revealed(claudeRoom.id, "narrow, Claude", window: window)
            let prompt7 = WorkbenchPresenter.composerPrompt(item("F000007"))
            check(placedClaude && store.conversation.draft == prompt7 && presenter.pendingPrompt(for: "F000007") != nil, "the second prompt waits in Claude’s composer")
            if let field = ComposerFocus.field(for: claudeRoom.id, in: window) {
                window.makeFirstResponder(field); field.selectAll(nil); field.delete(nil)
            }
            pump(0.6); presenter.refresh(store)
            check(store.conversation.draft.isEmpty && presenter.pendingPrompt(for: "F000007") == nil && (try? pendingFile.read())?.contains { $0.cardID == "F000007" } == false,
                  "clearing the prompt in the editor drops the link (and the saved one)")
            if let field = ComposerFocus.field(for: claudeRoom.id, in: window) {
                window.makeFirstResponder(field); field.insertText(prompt7, replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            pump(0.6)
            sendDraft(in: claudeRoom.id, pump)
            for _ in 0..<8 { pump(0.25); presenter.refresh(store) }
            check(RecordingTransport.sent.last?.text.contains("Forge card F000007") == true && item("F000007").sentPrompts == nil,
                  "the same prompt typed back and sent never marks the card sent")
        }

        // Replaced, then quit before Workbench looked: after reopening, sending it doesn't link.
        check(store.conversation.id == team.id || store.selectConversation(team.id), "the team room is open (no window)")
        let placed8 = presenter.send(item("F000008"), store: store)
        check(placed8 && store.savedConversation(claudeRoom.id)?.draft == WorkbenchPresenter.composerPrompt(item("F000008")),
              "the third prompt waits in Claude’s composer (placed \(placed8), notice “\(presenter.sendNotice?.text ?? "")”, draft “\(store.savedConversation(claudeRoom.id)?.draft.prefix(30) ?? "")”)")
        store.setDraft("Lunch order for Friday: two tacos.", for: claudeRoom.id)
        try relaunch("prompt replaced, Workbench hadn’t looked yet")
        check(presenter.pendingPrompt(for: "F000008") != nil && store.savedConversation(claudeRoom.id)?.draft == "Lunch order for Friday: two tacos.",
              "after reopening, the saved link is still there and the draft is the unrelated text")
        sendDraft(in: claudeRoom.id, pumpHeadless)
        for _ in 0..<4 { pumpHeadless(0.25); presenter.refresh(store) }
        check(RecordingTransport.sent.last?.text.contains("Lunch order for Friday: two tacos.") == true && item("F000008").sentPrompts == nil && presenter.pendingPrompt(for: "F000008") == nil,
              "sending the unrelated text never marks the card sent, and the link is gone (sent “\(RecordingTransport.sent.last?.text.prefix(60) ?? "")”, linked \(item("F000008").sentPrompts?.count ?? 0), waiting \(presenter.pendingPrompt(for: "F000008") != nil))")
        try relaunch("after the unrelated send")
        presenter.refresh(store)
        check(item("F000007").sentPrompts == nil && item("F000008").sentPrompts == nil && item("F000001").sentPrompts?.count == 1 && (try? pendingFile.read())?.contains { ["F000007", "F000008"].contains($0.cardID) } == false,
              "after another relaunch: neither cleared nor replaced card is marked sent; the sent one still shows its handoff once")

        print(failures == 0 ? "PASS: \(passes) Workbench roomy checks" : "FAIL: \(failures) of \(passes + failures) Workbench roomy checks")
        exit(failures == 0 ? 0 : 1)
    }
}
