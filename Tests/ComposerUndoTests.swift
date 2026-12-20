import Foundation
import AppKit
import SwiftUI

// Reviewer: our Codex. Cmd+Z in the composer (step-4 fixes).
// Run: swift Scripts/test.swift ComposerUndoTests
//
// Mounts the real NativeComposer (AttachmentTextView) in a window, the way the app does:
// the field is bound to the open room's draft and commits by room ID. Typing, Delete and
// Cmd+Z / Shift+Cmd+Z are delivered as key events: keyDown for typing, and the Edit menu's
// key equivalents for Undo/Redo, exactly as the menu bar routes them (to the window,
// which uses the first responder's undo manager). No store, provider or library.

@MainActor final class UndoRooms: ObservableObject {
    @Published var drafts: [UUID: String]
    @Published var current: UUID
    let a = UUID(), b = UUID()
    init() { drafts = [:]; current = a; drafts = [a: "Room A draft", b: "Room B draft"] }
}
private struct UndoHost: View {
    @ObservedObject var rooms: UndoRooms
    var body: some View {
        HStack(spacing: 0) {
            // The main writing space: whichever room is open (switching changes its owner).
            NativeComposer(text: Binding(get: { rooms.drafts[rooms.current] ?? "" }, set: { rooms.drafts[rooms.current] = $0 }),
                           enabled: true, addURLs: { _ in }, addImage: { _ in }, send: {}, owner: rooms.current,
                           commitDraft: { [weak rooms] text, id in rooms?.drafts[id] = text })
                .frame(width: 300, height: 150)
            // A second pane, always room B (two side-by-side rooms).
            NativeComposer(text: Binding(get: { rooms.drafts[rooms.b] ?? "" }, set: { rooms.drafts[rooms.b] = $0 }),
                           enabled: true, addURLs: { _ in }, addImage: { _ in }, send: {}, owner: rooms.b,
                           commitDraft: { [weak rooms] text, id in rooms?.drafts[id] = text })
                .frame(width: 300, height: 150)
        }.frame(width: 600, height: 150)
    }
}

@main struct ComposerUndoTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label + " · main=\(state())") }
        }
        var state: () -> String = { "" }
        func pump(_ ms: Double = 40) { RunLoop.current.run(until: Date().addingTimeInterval(ms / 1000)) }
        let rooms = UndoRooms()
        let host = NSHostingView(rootView: UndoHost(rooms: rooms))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 150), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderBack(nil)
        defer { window.close() }
        // The Edit menu's Undo and Redo, as the menu bar routes Cmd+Z / Shift+Cmd+Z.
        let edit = NSMenu(title: "Edit")
        let undoItem = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"); undoItem.target = window
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"); redoItem.target = window
        edit.addItem(undoItem); edit.addItem(redoItem)
        func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        }
        /// Cmd+Z through the Edit menu's key equivalent (true when the menu handled the key).
        @discardableResult func commandZ() -> Bool { edit.update(); let ran = edit.performKeyEquivalent(with: key("z", code: 6, flags: .command)); pump(); return ran }
        @discardableResult func shiftCommandZ() -> Bool { edit.update(); let ran = edit.performKeyEquivalent(with: key("Z", code: 6, flags: [.command, .shift])); pump(); return ran }
        func type(_ field: NSTextView, _ text: String) { for character in text { field.keyDown(with: key(String(character), code: 0)); pump(5) }; pump() }
        func delete(_ field: NSTextView, _ count: Int) { for _ in 0..<count { field.keyDown(with: key("\u{7f}", code: 51)); pump(5) }; pump() }
        func end(_ field: NSTextView) { field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0)) }
        /// Let the composer commit its typing (it waits a moment after the last key).
        func settle() { pump(Double(NativeComposer.commitDelay * 1000) + 120) }

        host.layoutSubtreeIfNeeded(); pump(150)
        func fields(in view: NSView) -> [AttachmentTextView] {
            (view as? AttachmentTextView).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        let found = fields(in: host).sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        guard found.count == 2 else { print("FAIL: mounted composers missing (\(found.count))"); exit(1) }
        let main = found[0], pane = found[1]
        state = { "\(main.string.debugDescription) pane=\(pane.string.debugDescription) A=\((rooms.drafts[rooms.a] ?? "").debugDescription) B=\((rooms.drafts[rooms.b] ?? "").debugDescription)" }

        print("SCENARIO: Cmd+Z undoes a deletion in the composer")
        check(main.allowsUndo && pane.allowsUndo, "the composer allows undo")
        check(main.string == "Room A draft", "the main composer shows room A's draft")
        window.makeFirstResponder(main); end(main)
        type(main, " typed")
        main.breakUndoCoalescing()
        delete(main, 6)
        settle()
        check(main.string == "Room A draft" && rooms.drafts[rooms.a] == "Room A draft", "typing then Delete leaves room A's draft as it was")
        check(commandZ(), "Cmd+Z runs Undo from the Edit menu's key equivalent")
        settle()
        check(main.string == "Room A draft typed" && rooms.drafts[rooms.a] == "Room A draft typed", "Cmd+Z brings the deleted text back, in room A's saved draft too")
        check(shiftCommandZ(), "Shift+Cmd+Z runs Redo")
        settle()
        check(main.string == "Room A draft" && rooms.drafts[rooms.a] == "Room A draft", "Shift+Cmd+Z deletes it again")
        check(commandZ(), "Cmd+Z again"); settle()
        check(main.string == "Room A draft typed", "undo, redo and undo again stay in room A")

        print("SCENARIO: delete text in room A, switch to room B, Cmd+Z never undoes into B's draft")
        end(main); main.breakUndoCoalescing()
        delete(main, 12) // "Room A draft typed" -> "Room A"
        settle()
        check(rooms.drafts[rooms.a] == "Room A", "room A's draft lost the deleted words")
        check(main.undoManager?.canUndo == true, "that deletion is undoable while A is open")
        rooms.current = rooms.b; pump(150)
        check(main.string == "Room B draft", "switching shows room B's draft in the same composer")
        check(main.undoManager?.canUndo == false, "room B starts with no undo history from room A")
        commandZ(); settle()
        check(main.string == "Room B draft" && rooms.drafts[rooms.b] == "Room B draft", "Cmd+Z in room B changes nothing in B's draft")
        check(rooms.drafts[rooms.a] == "Room A", "and room A's draft is untouched by it")
        // The same when the two drafts read alike (both empty): only the room changed.
        rooms.drafts[rooms.a] = "Gone soon"; rooms.current = rooms.a; pump(150)
        window.makeFirstResponder(main); end(main); delete(main, 9); settle()
        check(rooms.drafts[rooms.a] == "" && main.undoManager?.canUndo == true, "room A emptied by Delete")
        rooms.drafts[rooms.b] = ""; rooms.current = rooms.b; pump(150)
        commandZ(); settle()
        check(main.string.isEmpty && rooms.drafts[rooms.b] == "", "an empty room B never receives room A's deleted text")
        rooms.drafts[rooms.b] = "Room B draft"; rooms.current = rooms.a; pump(150)

        print("SCENARIO: two side-by-side composers keep separate undo histories")
        rooms.drafts[rooms.a] = "Left"; pump(150)
        window.makeFirstResponder(main); end(main); type(main, " one"); settle()
        window.makeFirstResponder(pane); end(pane); type(pane, " two"); settle()
        check(rooms.drafts[rooms.a] == "Left one" && rooms.drafts[rooms.b] == "Room B draft two", "each composer typed into its own room")
        window.makeFirstResponder(main); commandZ(); settle()
        check(rooms.drafts[rooms.a] == "Left" && rooms.drafts[rooms.b] == "Room B draft two", "Cmd+Z in A's composer undoes A's typing, not B's (the later edit)")
        window.makeFirstResponder(pane); commandZ(); settle()
        check(rooms.drafts[rooms.b] == "Room B draft" && rooms.drafts[rooms.a] == "Left", "Cmd+Z in B's composer undoes only B's typing")
        check(main.undoManager !== pane.undoManager, "the two composers use different undo managers")

        print("SCENARIO: a draft the app puts back starts a fresh history")
        window.makeFirstResponder(main); end(main); type(main, " sent"); settle()
        rooms.drafts[rooms.a] = ""; pump(150) // Send empties the composer
        commandZ(); settle()
        check(main.string.isEmpty && rooms.drafts[rooms.a] == "", "after Send clears the composer, Cmd+Z can't bring the sent text back")
        rooms.drafts[rooms.a] = "Restored unsent draft"; pump(150) // an unsent message returns
        check(main.string == "Restored unsent draft" && main.undoManager?.canUndo == false, "a restored draft has nothing to undo")

        print("ComposerUndoTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
