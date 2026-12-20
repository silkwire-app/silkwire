import AppKit
import SwiftUI
import Foundation

private final class WorkbenchAlexandriaWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct WorkbenchAlexandriaTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)

        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("WorkbenchAlexandria-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        var project = Project()
        project.name = "Workbench and Alexandria fixture"
        project.participants = ["claude"]
        project.autoPlaceholder = false

        var first = Conversation()
        first.projectID = project.id
        first.title = "Team room"
        first.draft = "First room’s draft"
        first.messages = [Message(author: "Jason", text: "Existing project conversation", state: "sent")]

        var second = Conversation()
        second.projectID = project.id
        second.title = "Second room"
        second.focusedAgent = "claude"
        second.recipient = "claude"
        second.roomMembers = ["claude"]

        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true
        preferences.backgroundRoom = false
        preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: first.id, conversations: [first, second],
                                              projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in
            UnavailableRemoteTestTransport(agent: agent)
        }, environment: environment, workspaceSandbox: environment, sqlite: false)
        defer { store.shutdown() }

        let pageID = UUID()
        guard case .saved = store.saveLibraryPage(id: pageID, section: LibrarySection.shared.rawValue,
                                                   title: "Private reference page", body: "## Test heading\n\nReference text.",
                                                   baseRevision: nil) else {
            throw nativeFailure("Could not save the fixture page")
        }
        let card = FeatureItem(id: "F000001", title: "Read the reference",
                               description: "[Open the reference](\(Alexandria.pageLink(id: pageID)))",
                               status: .proposed, originRoomID: first.id)
        let board = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        _ = try board.update {
            $0.items = [card]
            $0.nextID = 2
        }

        let defaults = SilkwireDefaults.store
        let settings: [String: Any] = [
            "silo.deck.v1": SiloNavigator.encode(.init(openIDs: [first.id, second.id], focusedID: first.id)),
            "silo.width": 520.0,
            "room.width.v1": 520.0,
            // Choices Alexandria no longer offers (Panels 1): they're dropped and it opens as the drawer.
            "alexandria.mode": "dock",
            "alexandria.placement": "full",
            WorkbenchLayout.widthKey: Double(WorkbenchLayout.defaultPanelWidth)
        ]
        let previous = settings.keys.map { ($0, defaults.object(forKey: $0)) } + [(ThemeChoice.storageKey, defaults.object(forKey: ThemeChoice.storageKey))]
        defer { for (key, value) in previous { defaults.set(value, forKey: key) } }
        for (key, value) in settings { defaults.set(value, forKey: key) }
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)

        let presenter = WorkbenchPresenter.shared
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("Silkwire.WorkbenchAlexandria." + UUID().uuidString))
        presenter.pasteboard = pasteboard
        defer { pasteboard.releaseGlobally() }
        presenter.refresh(store)
        AgentTestWorkbench.recording = true
        AlexandriaState.initialDrawer = nil

        let host = NSHostingView(rootView: ConversationView(store: store, notifications: CompletionNotifications()))
        let bounds = NSRect(x: 0, y: 0, width: 1800, height: 1000)
        host.frame = bounds
        let window = WorkbenchAlexandriaWindow(contentRect: bounds, styleMask: [.titled, .resizable, .fullSizeContentView],
                                                backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        func settle(_ seconds: TimeInterval = 0.5) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
        }
        func expect(_ condition: Bool, _ message: String) throws {
            guard condition else { throw nativeFailure(message) }
            print("PASS " + message)
        }
        func press(_ letter: String, keyCode: UInt16) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: letter, charactersIgnoringModifiers: letter,
                                               isARepeat: false, keyCode: keyCode) {
                    window.sendEvent(event)
                }
            }
        }
        func click(_ marker: String) throws {
            guard let frame = AgentTestWorkbench.shown[marker] else { throw nativeFailure("Control not rendered: " + marker) }
            let y = host.isFlipped ? frame.midY : host.bounds.height - frame.midY
            let point = host.convert(NSPoint(x: frame.midX, y: y), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    window.sendEvent(event)
                    settle(0.04)
                }
            }
        }

        settle(1.2)
        try expect(!NSApp.isActive && (window.frame.maxX < 0 || window.frame.maxY < 0), "Fixture window is offscreen")
        guard let library = AgentTestWorkbench.library else { throw nativeFailure("Conversation window did not mount") }
        try expect(ComposerFocus.focus(second.id, in: window), "The second room composer takes the keyboard")
        for (letter, keyCode) in [("d", 2), ("r", 15), ("a", 0), ("f", 3), ("t", 17)] as [(String, UInt16)] {
            press(letter, keyCode: keyCode)
        }
        settle()
        try expect(store.savedConversation(second.id)?.draft == "draft", "Typing creates an unsent draft in the second room")

        presenter.openCard = card.id
        library.toggleDrawer(.workbench)
        settle()
        try expect(library.featuresOpen && AlexandriaPanel.mounted.isEmpty && window.attachedSheet == nil
                   && WorkbenchFocus.room == second.id,
                   "Workbench opens alone and remembers the second room")
        try click("brief.alexandriaLink")
        settle()
        try expect(!library.featuresOpen && library.open && library.reading && library.screen == .page(pageID) && AgentTestWorkbench.drawerFrames["alexandria"] != nil,
                   "Clicking the card’s Alexandria link replaces Workbench with the linked page in Alexandria's drawer (drawer: \(String(describing: library.drawer)), screen: \(library.screen))")
        try expect(Array(AlexandriaPanel.mounted.values) == [.reader] && !AgentTestWorkbench.events.contains("multiple Alexandria surfaces"),
                   "A single Alexandria reader mounts without a separate browser")
        try expect(!AgentTestWorkbench.events.contains(where: { $0.hasPrefix("focus restore ") }),
                   "Composer restoration waits for Alexandria to close")

        try click("alexandria.close")
        settle()
        try expect(library.drawer == nil && AlexandriaPanel.mounted.isEmpty, "Closing Alexandria dismisses both overlays")
        try expect(ComposerFocus.focusedRoom(in: window) == second.id, "The keyboard returns to the second room")
        press("q", keyCode: 12)
        settle()
        try expect(ComposerFocus.field(for: second.id, in: window)?.string == "draftq"
                   && store.savedConversation(second.id)?.draft == "draftq"
                   && store.savedConversation(first.id)?.draft == first.draft
                   && store.savedConversation(second.id)?.messages.isEmpty == true,
                   "One keystroke extends only the original second-room draft, without sending")
        try expect(!AgentTestWorkbench.events.contains("site search appeared")
                   && !AgentTestWorkbench.events.contains("multiple Alexandria surfaces"),
                   "No Search popup or duplicate Alexandria surface appeared during the scenario")
    }
}
