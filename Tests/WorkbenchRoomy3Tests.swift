import AppKit
import SwiftUI
import Foundation

// Workbench roomy round 3 (Nov 23). The real window (ConversationView) hosted offscreen; no
// provider is contacted and Jason's clipboard is never touched (a private pasteboard is used).
//
//   1. The bottom bar follows the card's stage: Send and its note only before the card is sent,
//      then one plain step (Open Claude's room, Open the reviewer's room, Try it, Mark Done).
//      No status twice on one card. Send to and Assigned lock once sent; Change asks first.
//   2. Quieter card: empty sections are left out once the card is sent (Jason's reference stays);
//      a result sits beside the reference; clear space between sections; stage labels never
//      crowd at the narrowest width; the Back button has no tooltip over the title.
//   3. The brief never repeats "What to build:", and "Brief by" names who wrote or last edited it.
//   4. Focus: closing Workbench (a click on X, X, Esc, the anvil, ⌘[) puts the keyboard back where
//      Jason was; "Open Claude's room" leaves it in Claude's composer. One key typed right after
//      lands there, never in Search and never in the room he left, with and without unsent text.
//      Keys are real key events: typing goes through NSWindow.sendEvent to the first responder;
//      Esc and ⌘[ are posted to the app's queue, where the app reads them before any view.
// SILKWIRE_WORKBENCH_ROOMY3_SHOTS=<folder> receives pictures of some cases.
// SILKWIRE_WORKBENCH_ROOMY3_REPRO_ONLY=1 runs only the close-Workbench focus cases.

@MainActor private final class Roomy3Transport: NativeAgentTransport {
    static var sent: [(agent: String, text: String)] = []
    let agent: String
    init(agent: String) { self.agent = agent }
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-workbench-roomy3-" + UUID().uuidString)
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

private final class Roomy3Window: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct WorkbenchRoomy3Tests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        var failures = 0, passes = 0
        func check(_ ok: Bool, _ name: String) {
            if ok { passes += 1; print("PASS " + name) } else { failures += 1; print("FAIL " + name) }
        }
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("WorkbenchRoomy3-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_WORKBENCH_ROOMY3_SHOTS"]
        let reproOnly = ProcessInfo.processInfo.environment["SILKWIRE_WORKBENCH_ROOMY3_REPRO_ONLY"] != nil

        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
        let authors = ["Jason", "Claude", "Codex"]
        for index in 0..<30 {
            let author: String = authors[index % 3]
            team.messages.append(Message(author: author, text: "Message \(index + 1) in the team room. Enough words to wrap onto a second line in a medium room.",
                                         state: author == "Jason" ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(index - 200) * 60)))
        }
        var claudeRoom = Conversation(); claudeRoom.projectID = project.id; claudeRoom.title = "Claude · one on one"
        claudeRoom.focusedAgent = "claude"; claudeRoom.recipient = "claude"; claudeRoom.roomMembers = ["claude"]
        let sentID = UUID()
        claudeRoom.messages = [Message(id: sentID, author: "Jason", text: "Build it.\n\nWorkbench card F000001 · brief v1", state: "sent", createdAt: Date(timeIntervalSinceNow: -3600)),
                               Message(author: "Claude", text: "On it.", state: "completed", createdAt: Date(timeIntervalSinceNow: -3500))]
        var codexRoom = Conversation(); codexRoom.projectID = project.id; codexRoom.title = "Codex · one on one"
        codexRoom.focusedAgent = "codex"; codexRoom.recipient = "codex"; codexRoom.roomMembers = ["codex"]
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, claudeRoom, codexRoom], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in Roomy3Transport(agent: agent) }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", WorkbenchLayout.widthKey, ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        defaults.set(600.0, forKey: "room.width.v1")
        defaults.removeObject(forKey: WorkbenchLayout.widthKey)
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)

        // Two small pictures: Jason's reference and the builder's result.
        func png(_ color: NSColor) -> Data {
            let image = NSImage(size: NSSize(width: 320, height: 200))
            image.lockFocus(); color.setFill(); NSRect(x: 0, y: 0, width: 320, height: 200).fill()
            NSColor.white.setFill(); NSRect(x: 30, y: 30, width: 120, height: 60).fill(); image.unlockFocus()
            return NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        }
        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        let reference = try file.storeScreenshot(Attachment(name: "Jason sketch.png", mimeType: "image/png", data: png(.systemPurple)))
        var result = try file.storeScreenshot(Attachment(name: "Built panel.png", mimeType: "image/png", data: png(.systemTeal)))
        result.role = .result

        let labelledBrief = "What to build: Workbench opens over the chat as its own panel, and the room underneath keeps its width, scroll spot and draft.\n\nEach card says where its prompt goes."
        func card(_ id: String, _ title: String, _ status: FeatureStatus, owner: String? = nil, sendTo: String? = nil, reviewer: String? = nil,
                  text: String = "Synthetic card for the round 3 test.") -> FeatureItem {
            var item = FeatureItem(id: id, title: title, description: text, acceptanceCriteria: ["The room keeps its width", "The draft survives"],
                                   status: status, owner: owner, priority: .normal, originRoomID: team.id)
            item.sendTo = sendTo; item.reviewer = reviewer
            return item
        }
        let installedHere = FeatureInstallation(state: .installed, locations: ["Silkwire Staging · build e03818f"], note: "")
        _ = try file.update { board in
            var building = card("F000001", "Make Workbench roomier", .building, owner: "claude", sendTo: "claude", text: labelledBrief)
            building.sentPrompts = [FeatureSentPrompt(roomID: claudeRoom.id, messageID: sentID, to: "claude", version: 1, at: Date(timeIntervalSinceNow: -3600))]
            building.screenshots = [reference]
            var review = card("F000004", "Search never opens on its own", .review, owner: "claude", reviewer: "codex")
            review.screenshots = [reference, result]
            var installed = card("F000007", "Installed card", .done, owner: "claude"); installed.installation = installedHere
            var done = card("F000008", "Done card", .done, owner: "claude"); done.installation = installedHere; done.doneAt = Date(timeIntervalSinceNow: -600)
            var idea = card("F000009", "An idea that depends on another", .proposed, owner: "claude"); idea.dependencies = ["F000001"]
            var parked = card("F000011", "Parked while building", .building, owner: "claude"); parked.parked = true
            board.items = [building,
                           card("F000002", "Status line words", .ready, sendTo: "cc1"),
                           card("F000003", "Stop button keeps the draft", .ready, owner: "claude", sendTo: "claude"),
                           review,
                           card("F000005", "Review with no reviewer yet", .review, owner: "claude"),
                           card("F000006", "Ready for you to try", .readyToTest, owner: "claude"),
                           installed, done, idea,
                           card("F000010", "Built outside", .building, sendTo: "cc1"),
                           parked]
            board.nextID = 12
        }
        let presenter = WorkbenchPresenter.shared
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("app.silkwire.tests.workbench-roomy3." + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        presenter.pasteboard = pasteboard
        presenter.refresh(store)
        AgentTestWorkbench.recording = true
        func item(_ id: String) -> FeatureItem { presenter.board!.items.first { $0.id == id }! }

        if !reproOnly {
            // MARK: 1. The next step follows the stage (model)
            let expected: [(String, FeatureItem.NextAction, String?)] = [
                ("F000001", .openRoom("claude"), "Open Claude’s room"),   // Building, sent to Claude
                ("F000002", .send, "Copy"),                               // Ready, outside builder, not sent
                ("F000003", .send, "Send"),                               // Ready, not sent
                ("F000004", .openRoom("codex"), "Open Codex’s room"),     // Review, Codex reviewing
                ("F000005", .chooseReviewer, "Choose a reviewer"),
                ("F000006", .tryIt, "Try it"),                            // Ready for you
                ("F000007", .markDone, "Mark Done"),                      // Installed
                ("F000008", .none, nil),                                  // Done
                ("F000009", .send, "Send"),                               // Idea (not sent)
                ("F000010", .none, nil),                                  // an outside builder at work
                ("F000011", .none, nil)]                                  // parked
            for (id, action, label) in expected {
                let card = item(id)
                check(card.nextAction == action && card.nextActionLabel == label,
                      "\(id) \(card.stageLabel)\(card.isParked ? " (parked)" : ""): the bottom bar's step is \(label ?? "none") (got \(card.nextActionLabel ?? "none"))")
            }
            var readySent = item("F000003")
            readySent.sentPrompts = [FeatureSentPrompt(roomID: claudeRoom.id, messageID: UUID(), to: "claude", version: 1, at: Date())]
            check(readySent.isSent && readySent.nextAction == .openRoom("claude") && readySent.nextStep == "Waiting for Claude to start",
                  "Ready and sent to Claude: the step is Open Claude’s room while the status says Waiting for Claude to start")
            check(!item("F000002").isSent && !item("F000003").isSent && !item("F000009").isSent && item("F000001").isSent && item("F000004").isSent,
                  "only a card whose prompt has gone out counts as sent (Copy for an outside builder doesn’t)")
            check(item("F000006").nextStep == "Try it, then Mark installed", "Ready for you says “You’re up · Try it, then Mark installed”")
            check(WorkbenchCardText.installedLine(item("F000007")).hasPrefix("Installed in Silkwire Staging") && WorkbenchCardText.installedLine(item("F000008")).hasPrefix("Done · "),
                  "an installed card’s status says where; a Done card says Done and when")

            // Mark Done is Jason's alone.
            if let service = store.featuresService(project: project.id, room: team.id) {
                let before = try service.read()
                let after = try service.markDone("F000007", expected: before.revision, roomID: team.id)
                let marked = after.items.first { $0.id == "F000007" }!
                check(marked.doneAt != nil && marked.nextAction == .none && after.changes.last?.reason == "Marked Done" && after.changes.last?.actor == "Jason",
                      "Mark Done records the card Done, by Jason, and leaves no further step")
                var refused = ""
                do { _ = try service.markDone("F000006", expected: after.revision, roomID: team.id) } catch { refused = error.localizedDescription }
                check(refused.contains("Only an installed card"), "Mark Done refuses a card that isn’t installed (\(refused))")
                var undone = marked; undone.doneAt = nil
                refused = ""
                do { _ = try service.save(.init(expectedRevision: after.revision, item: undone, reason: "Not done"), actor: "claude", roomID: team.id) }
                catch { refused = error.localizedDescription }
                check(refused.contains("Only " + UserIdentity.prompt + " marks a card Done"), "a teammate can’t change Done (\(refused))")
                // Put F000007 back to Installed for the window checks.
                _ = try file.update { board in board.items[board.items.firstIndex { $0.id == "F000007" }!].doneAt = nil }
                presenter.refresh(store)
            } else { check(false, "the Workbench service is available") }

            // MARK: 3. Brief text (model)
            check(FeatureItem.withoutWhatToBuildLabel("What to build: Make it roomy.") == "Make it roomy."
                  && FeatureItem.withoutWhatToBuildLabel("**What to build:**\nMake it roomy.") == "Make it roomy."
                  && FeatureItem.withoutWhatToBuildLabel("## What to build\n\nMake it roomy.") == "Make it roomy."
                  && FeatureItem.withoutWhatToBuildLabel("what to build — make it roomy") == "make it roomy"
                  && FeatureItem.withoutWhatToBuildLabel("What to build") == "What to build"
                  && FeatureItem.withoutWhatToBuildLabel("Whatever we build, keep the draft.") == "Whatever we build, keep the draft.",
                  "a “What to build:” label at the top of the brief is left out (plain, bold, heading, dash); other text is untouched")
            let prompt = item("F000001").prompt
            check(prompt.contains("What to build\nWorkbench opens over the chat") && !prompt.lowercased().contains("what to build\nwhat to build"),
                  "the prompt says What to build once")
            var captionBoard = FeatureBoard(projectID: project.id)
            let blank = FeatureItem(id: "F000099", title: "Caption card", status: .proposed)
            captionBoard.record(blank, replacing: nil, actor: "Jason", roomID: team.id, reason: "Created the card")
            var written = blank; written.description = "Claude’s words."
            captionBoard.record(written, replacing: blank, actor: "claude", roomID: team.id, reason: "Wrote the brief")
            check(WorkbenchText.briefCaption(board: captionBoard, item: written) == "Brief by Claude",
                  "Jason made an empty card and Claude wrote its brief: “Brief by Claude” (was “Brief by Jason”)")
            var renamed = written; renamed.title = "Caption card, renamed"
            captionBoard.record(renamed, replacing: written, actor: "Jason", roomID: team.id, reason: "Renamed")
            check(WorkbenchText.briefCaption(board: captionBoard, item: renamed) == "Brief by Claude", "a title change isn’t an edit of the brief")
            var edited = renamed; edited.description = "Jason’s sharper words."
            captionBoard.record(edited, replacing: renamed, actor: "Jason", roomID: team.id, reason: "Edited the brief")
            let jasonEdit = WorkbenchText.briefCaption(board: captionBoard, item: edited)
            check(jasonEdit.hasPrefix("Brief by Claude · edited by Jason "), "Jason edited Claude’s brief: “\(jasonEdit)”")
            var again = edited; again.description = "Claude’s words again."
            captionBoard.record(again, replacing: edited, actor: "claude", roomID: team.id, reason: "Edited the brief")
            let claudeEdit = WorkbenchText.briefCaption(board: captionBoard, item: again)
            check(claudeEdit.hasPrefix("Brief by Claude · edited ") && !claudeEdit.contains("edited by"), "the writer edited it last: “\(claudeEdit)”")
            check(WorkbenchText.briefCaption(board: FeatureBoard(projectID: project.id), item: again) == "", "no history: no caption (it never guesses Jason)")
        }

        // MARK: Window helpers
        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is Roomy3Window { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
        }
        func capture(_ host: NSView, _ name: String) {
            guard let shots, let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
            try? files.createDirectory(atPath: shots, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: shots).appendingPathComponent(name + ".png"))
        }
        /// One real key press through the window, as the keyboard sends it to the first responder.
        func press(_ characters: String, keyCode: UInt16, in window: NSWindow) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: characters,
                                                   charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) else { continue }
                window.sendEvent(event)
            }
        }
        /// A key press posted to the app's own queue, as hardware input arrives: the app's key
        /// handling sees it before any view.
        func post(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: characters,
                                                   charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.2)
        }
        /// One real left click (down, then up) at a point in the window.
        func click(_ point: NSPoint, in window: NSWindow) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                window.sendEvent(event); pump(0.05)
            }
        }
        /// A real click in the middle of a frame recorded in the window's SwiftUI (top-left) space.
        func click(frame: CGRect, in window: NSWindow) {
            guard let host = window.contentView else { return }
            click(host.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil), in: window)
        }
        func searchField(_ host: NSView) -> NSTextField? {
            views(NSTextField.self, in: host).first { ($0.placeholderString ?? "").hasPrefix("Search") && $0.isEditable }
        }
        /// Where the window's keyboard is, in words.
        func keyboard(_ window: NSWindow) -> String {
            guard let responder = window.firstResponder else { return "nothing" }
            if let room = ComposerFocus.focusedRoom(in: window) { return store.conversations.first { $0.id == room }?.title ?? "a composer" }
            if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSTextField {
                return (field.placeholderString ?? "").hasPrefix("Search") ? "Search" : "the field " + (field.placeholderString ?? "?")
            }
            return String(describing: type(of: responder))
        }
        func composer(_ room: UUID, _ window: NSWindow) -> AttachmentTextView? { ComposerFocus.field(for: room, in: window) }
        func run(_ label: String, width: CGFloat = 1440, height: CGFloat = 900, body: (Roomy3Window, NSHostingView<AnyView>) throws -> Void) throws {
            AlexandriaState.initialDrawer = nil
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = Roomy3Window(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
            guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Test window must stay off screen") }
            print("— \(label)")
            try body(window, host)
        }
        func openWorkbench(_ card: String?) {
            AgentTestWorkbench.library?.setDrawer(.workbench, open: false); pump(0.3)
            AgentTestWorkbench.shown = [:]
            presenter.openCard = card
            AgentTestWorkbench.library?.setDrawer(.workbench, open: true); pump(1.0)
        }
        func shown(_ prefix: String) -> [String] { AgentTestWorkbench.shown.keys.filter { $0.hasPrefix(prefix) }.sorted() }

        if !reproOnly {
            // MARK: 1 and 2 on screen
            try run("the card at the default size") { window, host in
                let steps: [(String, String?)] = [("F000001", "Open Claude’s room"), ("F000002", "Copy"), ("F000003", "Send"), ("F000004", "Open Codex’s room"),
                                                   ("F000005", "Choose a reviewer"), ("F000006", "Try it"), ("F000007", "Mark Done"), ("F000008", nil), ("F000010", nil)]
                for (id, label) in steps {
                    openWorkbench(id)
                    let drawn = shown("footer.step:"), notes = shown("footer.note:")
                    let card = item(id)
                    check(drawn == (label.map { ["footer.step:" + $0] } ?? []), "\(id) \(card.stageLabel): the bottom bar shows \(label ?? "no step") (drew \(drawn))")
                    check(notes.isEmpty == card.isSent, "\(id): the note about what Send does shows only before the card is sent (\(notes))")
                    let locked = shown("locked.").filter { !$0.hasPrefix("locked.change.") }
                    check(card.isSent ? locked.contains("locked.sendTo:" + WorkbenchCardText.sendToValue(card)) && locked.contains { $0.hasPrefix("locked.assigned:") } : locked.isEmpty,
                          "\(id): Send to and Assigned are " + (card.isSent ? "plain text with Change once sent" : "menus before it’s sent") + " (\(locked))")
                    if card.status == .review { check(shown("meta.").isEmpty, "\(id): in Review the reviewer is named once, by the status line (not again under the title)") }
                    if id == "F000001" { capture(host, "card-building-default") }
                    if id == "F000004" { capture(host, "card-review-default") }
                }

                // Change asks first.
                openWorkbench("F000001")
                if let change = AgentTestWorkbench.shown["locked.change.sendTo"] {
                    var modal = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if NSApp.modalWindow != nil { modal = true; NSApp.abortModal() } }
                    click(frame: change, in: window); pump(0.8)
                    let sheet = window.attachedSheet
                    check(sheet != nil && !modal && AgentTestWorkbench.shown["locked.sendTo:Claude"] != nil,
                          "Change on Send to asks first (a question over the window) and changes nothing yet")
                    if let sheet {
                        capture(host, "change-asks-first")
                        let buttons = views(NSButton.self, in: sheet.contentView ?? NSView())
                        check(buttons.contains { $0.title == "Change" } && buttons.contains { $0.title == "Cancel" }, "the question offers Change and Cancel (\(buttons.map(\.title)))")
                        buttons.first { $0.title == "Change" }?.performClick(nil); pump(0.8)
                        check(window.attachedSheet == nil && AgentTestWorkbench.shown["locked.sendTo:Claude"] == nil && AgentTestWorkbench.shown["locked.assigned:Claude"] != nil,
                              "after Change, Send to is a menu again; Assigned stays locked")
                    }
                } else { check(false, "Send to’s Change is drawn") }

                // 2. Quieter: what's left out and what sits side by side.
                openWorkbench("F000001")
                check(shown("section.screenshots") == ["section.screenshots"] && AgentTestWorkbench.shown["shots.reference"] != nil
                      && AgentTestWorkbench.shown["shots.result"] == nil && AgentTestWorkbench.shown["shots.referenceEmpty"] == nil,
                      "Building: Jason’s reference stays; the empty “Claude’s result” is left out")
                check(AgentTestWorkbench.shown["section.linked"] == nil, "Building with no links: Linked (Future item None, Depends on None) is left out")
                let order = ["section.title", "section.stages", "section.status", "section.whatToBuild", "section.checks", "section.screenshots", "section.evidence"]
                let frames = order.compactMap { AgentTestWorkbench.shown[$0] }
                let gaps = zip(frames, frames.dropFirst()).map { $1.minY - $0.maxY }
                check(frames.count == order.count && gaps.allSatisfy { $0 >= 26 }, "clear space between sections: \(gaps.map { Int($0.rounded()) }) pt")
                if let first = AgentTestWorkbench.shown.keys.first(where: { $0.hasPrefix("brief.first:") }) {
                    check(!first.dropFirst("brief.first:".count).lowercased().hasPrefix("what to build"), "the brief under What to build doesn’t start with “What to build:” again (\(first))")
                } else { check(false, "the brief is drawn") }
                openWorkbench("F000004")
                if let left = AgentTestWorkbench.shown["shots.reference"], let right = AgentTestWorkbench.shown["shots.result"] {
                    check(abs(left.minY - right.minY) < 1 && right.minX > left.maxX,
                          "Review: the result sits beside Jason’s reference (reference \(Int(left.minX))–\(Int(left.maxX)), result \(Int(right.minX))–\(Int(right.maxX)))")
                } else { check(false, "Review: reference and result are both drawn") }
                openWorkbench("F000009")
                check(AgentTestWorkbench.shown["shots.referenceEmpty"] != nil && AgentTestWorkbench.shown["section.linked"] != nil,
                      "before it’s sent, an idea still says how to add a reference; a card with a dependency shows Linked")
                openWorkbench("F000011")
                check(AgentTestWorkbench.shown["section.screenshots"] == nil && shown("footer.step:").isEmpty, "a parked building card with no screenshots leaves both out and offers no step")
            }

            // Stage labels at the narrowest panel, and the Back button.
            for (name, panel) in [("narrowest", WorkbenchLayout.minimumPanelWidth), ("default", WorkbenchLayout.defaultPanelWidth)] {
                defaults.set(Double(panel), forKey: WorkbenchLayout.widthKey)
                try run("stage labels, \(name) panel (\(Int(panel)) pt)", width: name == "narrowest" ? 1000 : 1440, height: name == "narrowest" ? 700 : 900) { _, host in
                    for id in ["F000006", "F000007"] {
                        openWorkbench(id)
                        let labels = (0..<6).compactMap { AgentTestWorkbench.shown["stage.label:\($0)"] }
                        let gaps = zip(labels, labels.dropFirst()).map { $1.minX - $0.maxX }
                        check(labels.count == 6 && gaps.allSatisfy { $0 >= 4 } && labels.allSatisfy { $0.height <= 34 },
                              "\(name): \(id)’s six stage labels each keep to their column, at least 4 pt apart (\(gaps.map { Int($0.rounded()) })), two lines at most")
                    }
                    capture(host, "stages-\(name)")
                }
            }
            defaults.removeObject(forKey: WorkbenchLayout.widthKey)
            let source = (try? String(contentsOfFile: "Sources/Silkwire/WorkbenchCardPage.swift", encoding: .utf8)) ?? ""
            if let start = source.range(of: "private var topBar"), let end = source.range(of: "Spacer()", range: start.upperBound..<source.endIndex) {
                check(!source[start.upperBound..<end.lowerBound].contains(".help("), "the Back button has no tooltip to open over the card’s title")
            } else { check(false, "the card’s top bar source is readable") }
        }

        // MARK: 4. Focus after closing Workbench
        enum Close: String, CaseIterable { case click = "a click on X", x = "X", escape = "Esc", anvil = "the anvil", back = "⌘[" }
        func close(_ how: Close, _ window: NSWindow) {
            switch how {
            case .click:
                guard let frame = AgentTestWorkbench.closeFrame else { print("  (no X frame recorded)"); return }
                click(frame: frame, in: window)
            // X calls the panel's close; the anvil is the rail's toggle.
            case .x: AgentTestWorkbench.library?.setDrawer(.workbench, open: false)
            case .anvil: AgentTestWorkbench.library?.toggleDrawer(.workbench)
            case .escape: post("\u{1b}", keyCode: 53, in: window)
            case .back:
                // ⌘[ on a card goes back to the list; on the list it closes Workbench.
                post("[", keyCode: 33, modifiers: .command, in: window); pump(0.5)
                if AgentTestWorkbench.library?.featuresOpen == true { post("[", keyCode: 33, modifiers: .command, in: window) }
            }
            pump(0.9)
        }
        /// Puts the keyboard at the end of a room's composer, as a click there would.
        func focus(_ room: UUID, _ window: NSWindow) -> Bool {
            guard let field = composer(room, window) else { return false }
            window.makeFirstResponder(field); field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0)); pump(0.3)
            return window.firstResponder === field
        }
        /// Types "q" and says where it went: the composer it landed in, Search, or nowhere; and
        /// whether nothing else changed.
        func typeQ(_ window: NSWindow, _ host: NSView, expect room: UUID, before: [UUID: String]) -> (String, Bool) {
            let searchBefore = searchField(host)?.stringValue ?? ""
            press("q", keyCode: 12, in: window); pump(0.4)
            var landed = "nowhere", others = true
            for (id, text) in before {
                let now = composer(id, window)?.string ?? text
                guard now != text else { continue }
                if now.count == text.count + 1 && now.replacingOccurrences(of: "q", with: "") == text.replacingOccurrences(of: "q", with: "") {
                    landed = store.conversations.first { $0.id == id }?.title ?? "?"
                }
                if id != room { others = false }
            }
            if (searchField(host)?.stringValue ?? "") != searchBefore { landed = "Search"; others = false }
            return (landed, others)
        }
        func reset(_ window: NSWindow, _ host: NSView, drafts: [UUID: String]) {
            AgentTestWorkbench.library?.setDrawer(.workbench, open: false); presenter.openCard = nil; pump(0.3)
            if store.conversation.id != team.id { _ = store.selectConversation(team.id); pump(0.6) }
            for (id, text) in drafts { store.setDraft(text, for: id); composer(id, window)?.string = text }
            searchField(host)?.stringValue = ""
            window.makeFirstResponder(nil); pump(0.4)
        }
        let rooms = [team.id, claudeRoom.id, codexRoom.id]
        for draft in [false, true] {
            let word = draft ? "with" : "without"
            try run("focus, \(word) unsent text in a composer") { window, host in
                let drafts = Dictionary(uniqueKeysWithValues: rooms.map { ($0, draft && $0 == team.id ? "Half-written note" : "") })
                for how in Close.allCases {
                    reset(window, host, drafts: drafts)
                    guard focus(team.id, window) else { check(false, "the team composer takes the keyboard"); return }
                    openWorkbench("F000001")
                    let inside = keyboard(window)
                    AgentTestWorkbench.events.removeAll()
                    close(how, window)
                    let open = AgentTestWorkbench.library?.featuresOpen == true
                    let after = keyboard(window)
                    let before = Dictionary(uniqueKeysWithValues: rooms.map { ($0, composer($0, window)?.string ?? "") })
                    let (landed, clean) = typeQ(window, host, expect: team.id, before: before)
                    // What Jason might do next that a test window can't show by itself: the window
                    // becomes key again (back from another app).
                    window.resignKey(); window.becomeKey(); pump(0.4)
                    let rekeyed = keyboard(window)
                    print("  \(how.rawValue): keyboard while open \(inside) · after closing \(after) · “q” landed in \(landed) · after the window is key again \(rekeyed) · events \(AgentTestWorkbench.events)")
                    if reproOnly { capture(host, "repro-\(draft ? "draft" : "empty")-\(how.rawValue.replacingOccurrences(of: "⌘[", with: "cmd-bracket").replacingOccurrences(of: " ", with: "-"))") }
                    check(!open, "\(word) a draft: \(how.rawValue) closes Workbench")
                    check(after == "Collaboration", "\(word) a draft: after \(how.rawValue) the keyboard is back in the team composer (was \(after))")
                    check(landed == "Collaboration" && clean, "\(word) a draft: one key typed right after \(how.rawValue) lands in the team composer, not Search (\(landed))")
                    check(rekeyed == "Collaboration", "\(word) a draft: when the window is key again after \(how.rawValue), the keyboard is still in the team composer")
                }
                if reproOnly { return }

                // "Open Claude's room": a real click on the card's bottom bar.
                for place in ["the team composer", "Claude’s composer"] {
                    let start = Dictionary(uniqueKeysWithValues: rooms.map { id -> (UUID, String) in
                        guard draft else { return (id, "") }
                        return (id, place == "the team composer" ? (id == team.id ? "Half-written note" : "") : (id == claudeRoom.id ? "Claude, also" : ""))
                    })
                    let label = draft ? "unsent text in " + place : "no unsent text"
                    reset(window, host, drafts: start)
                    guard focus(team.id, window) else { check(false, "the team composer takes the keyboard"); return }
                    openWorkbench("F000001")
                    guard let button = AgentTestWorkbench.shown["footer.step:Open Claude’s room"] else { check(false, "Open Claude’s room is drawn"); continue }
                    click(frame: button, in: window); pump(1.2)
                    let open = AgentTestWorkbench.library?.featuresOpen == true
                    let after = keyboard(window)
                    let before = Dictionary(uniqueKeysWithValues: rooms.map { ($0, composer($0, window)?.string ?? start[$0] ?? "") })
                    let (landed, clean) = typeQ(window, host, expect: claudeRoom.id, before: before)
                    let teamKept = (store.conversations.first { $0.id == team.id }?.draft ?? "") == (start[team.id] ?? "")
                    print("  Open Claude’s room (\(label)): open \(store.conversation.title) · keyboard \(after) · “q” landed in \(landed)")
                    if place == "the team composer" { capture(host, "open-claude-room-\(draft ? "draft" : "empty")") }
                    check(!open && store.conversation.id == claudeRoom.id, "\(label): Open Claude’s room opens it and closes Workbench")
                    check(after == "Claude · one on one", "\(label): the keyboard is in Claude’s composer (was \(after))")
                    check(landed == "Claude · one on one" && clean && teamKept,
                          "\(label): one key typed right after lands in Claude’s composer, never Search or the team room he left (\(landed))")
                    if !draft { break }
                }

                // Jason was typing in a side column (Codex's room beside the team room).
                defaults.set(SiloNavigator.encode(.init(openIDs: [team.id, codexRoom.id], focusedID: team.id)), forKey: "silo.deck.v1")
                let sideDrafts = Dictionary(uniqueKeysWithValues: rooms.map { ($0, draft && $0 == codexRoom.id ? "Codex, one more thing" : "") })
                reset(window, host, drafts: sideDrafts)
                _ = store.selectConversation(codexRoom.id); pump(0.6); _ = store.selectConversation(team.id); pump(0.8)
                for how in [Close.x, .escape] {
                    reset(window, host, drafts: sideDrafts)
                    guard focus(codexRoom.id, window) else { print("  (Codex’s column isn’t mounted beside the team room in this window; side-column case skipped)"); break }
                    openWorkbench("F000001")
                    close(how, window)
                    let before = Dictionary(uniqueKeysWithValues: rooms.map { ($0, composer($0, window)?.string ?? "") })
                    let after = keyboard(window)
                    let (landed, clean) = typeQ(window, host, expect: codexRoom.id, before: before)
                    check(after == "Codex · one on one" && landed == "Codex · one on one" && clean,
                          "\(word) a draft: typing in Codex’s column beside the team room, then \(how.rawValue): the keyboard and the next key go back to Codex’s composer (\(after), \(landed))")
                }
                defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
            }
        }

        print("\(passes) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
