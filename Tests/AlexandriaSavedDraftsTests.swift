import AppKit
import SwiftUI
import Foundation

// focused-update-1, part 3: saved pages stop showing as "Unsaved drafts".
// Rendered offscreen (synthetic library, isolated preferences). Only APIs that exist on
// ffecc9c are used, so the base run fails on behaviour, not on compilation.

private final class DraftsWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct AlexandriaSavedDraftsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { fatalError("REFUSED offscreen installation") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
        var failures = 0
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }

        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("AlexandriaSavedDrafts-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        var project = Project(); project.name = "Drafts fixture"; project.participants = ["claude"]; project.autoPlaceholder = false
        var other = Project(); other.name = "Other Project"; other.participants = ["claude"]; other.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Room"
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project, other], preferences: WorkspacePreferences())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in UnavailableRemoteTestTransport(agent: agent) },
                                      environment: environment, workspaceSandbox: environment, sqlite: false)
        defer { store.shutdown() }

        var window: DraftsWindow?
        var host: NSView?
        func settle(_ seconds: TimeInterval = 0.4) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005)); host?.layoutSubtreeIfNeeded(); window?.displayIfNeeded()
            }
        }
        func show(_ state: AlexandriaState) {
            window?.orderOut(nil); window?.contentView = nil
            let view = NSHostingView(rootView: AlexandriaPanel(store: store, state: state).frame(width: 820, height: 720))
            let bounds = NSRect(x: 0, y: 0, width: 820, height: 720)
            view.frame = bounds
            let w = DraftsWindow(contentRect: bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false; w.contentView = view; w.orderFront(nil)
            window = w; host = view
            settle()
        }
        func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
        func axLabel(_ n: NSObject) -> String? { n.responds(to: NSSelectorFromString("accessibilityLabel")) ? n.value(forKey: "accessibilityLabel") as? String : nil }
        func axChildren(_ n: NSObject) -> [NSObject] { n.responds(to: NSSelectorFromString("accessibilityChildren")) ? (n.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] }
        func axFrame(_ n: NSObject) -> NSRect { n.responds(to: NSSelectorFromString("accessibilityFrame")) ? (n.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero : .zero }
        /// A real mouse click on the control VoiceOver calls `label`.
        func click(_ label: String) -> Bool {
            guard let window, let host else { return false }
            func find(_ n: NSObject, _ depth: Int) -> NSRect? {
                if depth > 80 { return nil }
                if axLabel(n) == label, axFrame(n).width > 0 { return window.convertFromScreen(axFrame(n)) }
                for c in axChildren(n) { if let f = find(c, depth + 1) { return f } }
                return nil
            }
            guard let frame = find(host, 0) else { print("    (no control labelled \(label))"); return false }
            let point = NSPoint(x: frame.midX, y: frame.midY)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                   context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!, atStart: false)
                settle(0.1)
            }
            settle(0.6)
            return true
        }
        /// Types the way the keyboard does: into the title field's field editor, or the body's text view.
        func type(title: String?, body: String?, titleLast: Bool) {
            guard let window, let host else { return }
            let all = views(host)
            let field = all.compactMap { $0 as? NSTextField }.first { $0.isEditable }
            let text = all.compactMap { $0 as? NSTextView }.first { $0.isEditable && !$0.isFieldEditor }
            func typeTitle() { if let field, let title { window.makeFirstResponder(field); settle(0.2); (window.fieldEditor(false, for: field) as? NSTextView)?.insertText(title, replacementRange: NSRange(location: NSNotFound, length: 0)); settle(0.2) } }
            func typeBody() { if let text, let body { window.makeFirstResponder(text); settle(0.2); text.insertText(body, replacementRange: NSRange(location: NSNotFound, length: 0)); settle(0.2) } }
            if titleLast { typeBody(); typeTitle() } else { typeTitle(); typeBody() }
            if titleLast, let field { window.makeFirstResponder(field); settle(0.2) }
        }
        func describe(_ drafts: [UUID: AlexandriaState.Draft]) -> String { drafts.map { "\($0.key.uuidString.prefix(8)) '\($0.value.title)' \($0.value.section)" }.joined(separator: ", ") }

        // 1. Jason's case: a new page saved with the title field still holding the keyboard.
        let defaultsA = IsolatedDefaults(suiteName: "AlexandriaSavedDrafts-A-" + UUID().uuidString)!
        let a = AlexandriaState(defaults: defaultsA)
        a.open = true
        show(a)
        for section in [LibrarySection.vaults, .reviewCode, .shared] {
            a.startNew(in: section, projectID: project.id)
            let id = a.editing!
            settle()
            type(title: "Saved in " + section.rawValue, body: "Text for " + section.rawValue, titleLast: true)
            _ = click("Save")
            let page = store.libraryPages.first { $0.id == id }
            check(page?.title == "Saved in " + section.rawValue && page?.body == "Text for " + section.rawValue, "\(section.fullTitle): the page is saved with its title and text")
            check(a.drafts[id] == nil, "\(section.fullTitle): saving clears its own draft, even with the title field focused (drafts: \(describe(a.drafts)))")
        }
        a.go(.home); settle()
        check(a.drafts(for: project.id).isEmpty, "Home lists no \"New page · Not saved yet\" entry for the three saved pages (drafts: \(describe(a.drafts)))")
        check(AlexandriaState(defaults: defaultsA).drafts.isEmpty, "after a relaunch, no draft comes back for a saved page")

        // 2. An untitled save gets a title, and two identical "New page" drafts in different
        //    sections stay separate: saving one leaves the other exactly as it was.
        a.startNew(in: .shared, projectID: project.id); let sharedDraft = a.editing!; settle()
        a.startNew(in: .reviewCode, projectID: project.id); let codeDraft = a.editing!; settle()
        check(sharedDraft != codeDraft && a.drafts[sharedDraft] != nil && a.drafts[codeDraft] != nil, "two identical \"New page\" drafts exist, one in Shared and one in Outside Reviews › Code")
        let before = a.drafts[sharedDraft]
        type(title: nil, body: "Untitled notes", titleLast: false)
        _ = click("Save")
        let untitled = store.libraryPages.first { $0.id == codeDraft }
        check(untitled?.title == "Untitled page" && untitled?.body == "Untitled notes" && untitled?.librarySection == .reviewCode, "an untitled save is saved as “Untitled page” in its own section (got \(untitled?.title ?? "nothing saved"))")
        check(a.drafts[codeDraft] == nil, "the saved draft is cleared")
        check(a.drafts[sharedDraft] != nil && a.drafts[sharedDraft] == before, "the other identical \"New page\" draft (Shared) remains, unchanged")
        a.discardDraftForTest(sharedDraft)

        // 3. The one-time cleanup clears a stale draft only when it is tied to its own saved page.
        let pageP1 = UUID(), pageP2 = UUID(), pageP3 = UUID(), pageP4 = UUID(), pageP5 = UUID(), pageP6 = UUID(), pageP7 = UUID()
        for (id, title, body) in [(pageP1, "Phantom page", "Saved words one"), (pageP2, "Exact page", "Saved words two"), (pageP3, "Edited page", "Saved words three"), (pageP4, "Twin text page", "Shared twin text"),
                                  (pageP5, "Emptied page", "Words Jason is clearing"), (pageP6, "Emptied page two", "More words to clear"), (pageP7, "Reverted page", "Version one words")] {
            guard case .saved = store.saveLibraryPage(id: id, section: LibrarySection.shared.rawValue, title: title, body: body, baseRevision: nil) else { throw nativeFailure("fixture page") }
        }
        let otherID = UUID(), twinID = UUID(), freshID = UUID()
        let seeded: [UUID: AlexandriaState.Draft] = [
            pageP1: .init(projectID: project.id, title: "", body: "", section: "vaults", baseRevision: nil),                       // phantom tied to its own saved page
            pageP2: .init(projectID: project.id, title: "Exact page", body: "Saved words two", section: "shared", baseRevision: 1),  // its own page's saved text
            pageP3: .init(projectID: project.id, title: "Edited page", body: "Unsaved new words", section: "shared", baseRevision: 1), // real unsaved edits
            twinID: .init(projectID: project.id, title: "Twin text page", body: "Shared twin text", section: "shared", baseRevision: nil), // same text as another page: no proof
            freshID: .init(projectID: project.id, title: "", body: "", section: "reviewCode", baseRevision: nil),                 // blank, tied to nothing
            otherID: .init(projectID: other.id, title: "", body: "", section: "shared", baseRevision: nil),                      // another Project's draft
            // focused-update-2: Jason opened these saved pages with Edit and deliberately cleared their text.
            pageP5: .init(projectID: project.id, title: "Emptied page", body: "", section: "shared", baseRevision: 1),
            pageP6: .init(projectID: project.id, title: "Emptied page two", body: "", section: "shared", baseRevision: 1),
            // ...and set this one back to the text of an older version (kept in History).
            pageP7: .init(projectID: project.id, title: "Reverted page", body: "Version one words", section: "shared", baseRevision: 2),
        ]
        guard case .saved = store.saveLibraryPage(id: pageP7, section: LibrarySection.shared.rawValue, title: "Reverted page", body: "Version two words", baseRevision: 1) else { throw nativeFailure("fixture revision") }
        let defaultsB = IsolatedDefaults(suiteName: "AlexandriaSavedDrafts-B-" + UUID().uuidString)!
        defaultsB.set(try JSONEncoder().encode(seeded), forKey: AlexandriaState.draftsKey)
        let b = AlexandriaState(defaults: defaultsB)
        b.open = true
        show(b)
        check(b.drafts[pageP1] == nil, "a stale draft tied to its own saved page (blank) is cleared")
        check(b.drafts[pageP2] == nil, "a stale draft holding exactly its own page's saved text is cleared")
        check(b.drafts[pageP3] == seeded[pageP3], "a draft with unsaved edits to its own page is kept, text unchanged")
        check(b.drafts[twinID] == seeded[twinID], "a draft whose text matches a different page is kept (matching text is not proof)")
        check(b.drafts[freshID] == seeded[freshID], "a blank draft tied to no saved page is kept")
        check(b.drafts[otherID] == seeded[otherID], "another Project's draft is kept")
        let reloaded = AlexandriaState(defaults: defaultsB)
        check(reloaded.drafts == b.drafts, "the cleanup is saved: a relaunch shows the same drafts")
        for id in [pageP1, pageP2, pageP3, pageP4, pageP5, pageP6] { check(store.libraryPages.first { $0.id == id }?.revision == 1, "saved page \(id.uuidString.prefix(8)) is not changed by the cleanup") }

        // focused-update-2, blocker 1: an emptied body is a real edit, never proof of nothing to save.
        check(b.drafts[pageP5] == seeded[pageP5] && b.drafts[pageP6] == seeded[pageP6], "a saved page's draft that Jason emptied on purpose survives the cleanup")
        check(b.drafts[pageP7] == seeded[pageP7], "a draft set back to an older version's text survives the cleanup")
        check(reloaded.drafts[pageP5] == seeded[pageP5] && reloaded.drafts[pageP6] == seeded[pageP6] && reloaded.drafts[pageP7] == seeded[pageP7], "and they survive a relaunch")
        // It can still be saved: the page's text is cleared, as Jason meant.
        b.editing = pageP5; b.go(.page(pageP5)); settle()
        _ = click("Save")
        let emptied = store.libraryPages.first { $0.id == pageP5 }
        check(emptied?.body == "" && emptied?.revision == 2 && b.drafts[pageP5] == nil, "the emptied draft can still be saved: the page is now empty, version 2 (got \(emptied.map { "\($0.revision) '\($0.body)'" } ?? "missing"))")
        // Or cancelled: Cancel asks first, and Discard drops only that draft, leaving the page as saved.
        b.editing = pageP6; b.go(.page(pageP6)); settle()
        _ = click("Cancel")
        func clickAny(_ label: String) -> Bool {
            for w in NSApp.windows where w.isVisible || w.isSheet {
                guard let view = w.contentView else { continue }
                func find(_ n: NSObject, _ d: Int) -> NSObject? {
                    if d > 80 { return nil }
                    if axLabel(n) == label { return n }
                    for c in axChildren(n) { if let f = find(c, d + 1) { return f } }
                    return nil
                }
                if let button = find(view, 0) { _ = button.perform(NSSelectorFromString("accessibilityPerformPress")); settle(0.6); return true }
            }
            return false
        }
        let asked = clickAny("Discard changes")
        check(asked && b.drafts[pageP6] == nil && store.libraryPages.first { $0.id == pageP6 }?.body == "More words to clear", "the emptied draft can still be cancelled: Cancel asks, Discard drops it, and the saved page keeps its text")

        window?.orderOut(nil)
        print(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}

extension AlexandriaState {
    /// Test helper built from public state only (works on every version).
    @MainActor func discardDraftForTest(_ id: UUID) { drafts[id] = nil; if editing == id { editing = nil } }
}
