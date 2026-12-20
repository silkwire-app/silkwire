import AppKit
import Foundation
import SwiftUI

// Workbench Step 4, item 3: when Save refuses a field inside the collapsed "Build records and
// installation" section, the sheet opens the section, outlines that field and moves focus to it.
// A real Edit sheet is mounted offscreen in a window that says it is the key window (so keyboard
// focus behaves as in Jason's window). Nothing is shown on screen.

@MainActor private final class RevealTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-workbench-reveal-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Reveal fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class RevealKeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

@main struct WorkbenchRecordsRevealTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        var failures = 0, passes = 0
        func check(_ ok: Bool, _ name: String) {
            if ok { passes += 1; print("PASS " + name) } else { failures += 1; print("FAIL " + name) }
        }

        // MARK: Which field each refusal is about (the rules' own words).
        let wording: [(String, WorkbenchRecordsField?)] = [
            ("Building and later need the builder’s task and workspace. Choose them under Build records.", .task),
            ("Select an existing task and workspace owned by the assigned teammate.", .task),
            ("Building needs an active existing task claim.", .task),
            ("Choose an exact candidate revision.", .candidate),
            ("Review needs a finished transferable candidate receipt for the exact revision; an agent success claim is insufficient.", .candidate),
            ("Verify this exact outside delivery before attaching approval or passing checks.", .candidate),
            ("Link the existing independent review of this workspace.", .review),
            ("An independent approved exact-head review is required.", .review),
            ("Build/test evidence must follow the exact candidate checkpoint, with no later source edits.", .build),
            ("Recorded untruncated passing build AND test checks are required; failed, skipped and unconfirmed checks do not pass.", .build),
            ("Build evidence is outside this Project.", .build),
            ("Reviewed build aaaaaaa, but this app is build ccccccc. Install the reviewed build, then mark it installed. The card stays Ready for you.", .installation),
            ("Installed needs where it’s installed.", .locations),
            ("reason is empty. Say in a few words why you’re changing the card, and try again.", .reason),
            ("Title is required. Add a short title.", nil),
            ("How we’ll know it’s right needs at least one check.", nil),
            ("Assigned teammate is required from Building on. Choose the builder.", nil),
            ("Only Jason can set priority. Leave it out and try again.", nil),
        ]
        for (message, field) in wording {
            check(WorkbenchRecordsField.field(for: message) == field, "“\(message.prefix(60))…” points at \(field?.rawValue ?? "no records field")")
        }

        // MARK: Fixture library
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("WorkbenchReveal-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        room.messages = [Message(author: "Jason", text: "Reveal test room.", state: "sent", createdAt: Date())]
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in RevealTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard let service = store.featuresService(project: project.id, room: room.id) else { throw nativeFailure("Workbench unavailable") }
        var board = try service.save(.init(expectedRevision: 0, item: FeatureItem(title: "Reveal card", description: "A brief.", acceptanceCriteria: ["It works"]), reason: "Seed"),
                                     actor: "Jason", roomID: room.id)
        let seeded = board.items[0]

        func pump(_ seconds: Double) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is RevealKeyWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        /// The sheet as drawn, for the handoff (SILKWIRE_WORKBENCH_REVEAL_SHOTS=<folder>).
        func picture(_ window: NSWindow, _ name: String) {
            guard let folder = ProcessInfo.processInfo.environment["SILKWIRE_WORKBENCH_REVEAL_SHOTS"], let host = window.contentView,
                  let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try? files.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        /// Mounts a real Edit sheet for a card, runs the steps, and closes it.
        func sheet(_ label: String, item: FeatureItem, _ steps: (RevealKeyWindow, () -> Bool) -> Void) {
            board = (try? service.read()) ?? board
            var closed = false
            let snapshot = FeatureEditorSnapshot(projectID: project.id, roomID: room.id, revision: board.revision, item: item)
            let host = NSHostingView(rootView: FeatureEditor(store: store, snapshot: snapshot, saved: {}, close: { closed = true })
                .frame(width: 858, height: 760).environment(\.colorScheme, .dark))
            host.frame = NSRect(x: 0, y: 0, width: 858, height: 760)
            let window = RevealKeyWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            pump(0.8)
            print("— \(label)")
            check(!NSApplication.shared.isActive && (window.frame.maxX < 0 || window.frame.maxY < 0), "\(label): the sheet stays off screen")
            check(!WorkbenchEditorTesting.recordsOpen, "\(label): Build records and installation starts collapsed")
            steps(window) { closed }
        }

        // 1. Building without the builder's task: the sheet's own required-field check.
        var building = seeded
        building.status = .building; building.owner = "claude"; building.work = nil; building.buildStart = nil
        sheet("missing task", item: building) { window, closed in
            WorkbenchEditorTesting.actions.send(.save); pump(1.0)
            check(!closed(), "missing task: Save is refused and the sheet stays open")
            check(WorkbenchEditorTesting.recordsOpen, "missing task: Build records and installation opens")
            check(WorkbenchEditorTesting.flagged == .task, "missing task: Task and workspace is outlined (flagged: \(WorkbenchEditorTesting.flagged?.rawValue ?? "none"))")
            check(WorkbenchEditorTesting.focused == .task, "missing task: focus moves to Task and workspace (focus: \(WorkbenchEditorTesting.focused?.rawValue ?? "none"))")
            picture(window, "refused-missing-task")
        }

        // 2. An empty change reason: the rules' refusal, about a text field in the section.
        sheet("empty reason", item: seeded) { window, closed in
            WorkbenchEditorTesting.actions.send(.setReason("")); pump(0.3)
            WorkbenchEditorTesting.actions.send(.save); pump(1.0)
            check(!closed(), "empty reason: Save is refused and the sheet stays open")
            check(WorkbenchEditorTesting.recordsOpen, "empty reason: Build records and installation opens")
            check(WorkbenchEditorTesting.flagged == .reason, "empty reason: Change reason is outlined (flagged: \(WorkbenchEditorTesting.flagged?.rawValue ?? "none"))")
            check(WorkbenchEditorTesting.focused == .reason, "empty reason: focus moves to Change reason (focus: \(WorkbenchEditorTesting.focused?.rawValue ?? "none"))")
            let editor = window.firstResponder as? NSTextView
            picture(window, "refused-empty-reason")
            check(editor?.isFieldEditor == true, "empty reason: the caret is in a text field (first responder: \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "none"))")
            // Corrected, it saves.
            WorkbenchEditorTesting.actions.send(.setReason("Reveal test")); pump(0.3)
            WorkbenchEditorTesting.actions.send(.save); pump(1.0)
            check(closed(), "empty reason: with a reason, Save goes through")
        }

        // 3. A refusal about a field outside the section leaves it closed.
        var untitled = seeded
        untitled.title = " "
        sheet("missing title", item: untitled) { window, closed in
            WorkbenchEditorTesting.actions.send(.save); pump(1.0)
            check(!closed(), "missing title: Save is refused")
            check(!WorkbenchEditorTesting.recordsOpen && WorkbenchEditorTesting.flagged == nil,
                  "missing title: Build records and installation stays closed (the title is in view)")
        }

        print(failures == 0 ? "PASS: \(passes) Workbench records reveal checks" : "FAIL: \(failures) of \(passes + failures) Workbench records reveal checks")
        exit(failures == 0 ? 0 : 1)
    }
}
