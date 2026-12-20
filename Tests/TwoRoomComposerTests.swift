import Foundation
import AppKit

// Reviewer: our Codex. Two-room composer fixes, from Jason's live test on ef59166 with
// Settings > General > Conversation > the two-rooms setting ON (store.livePanes).
// Run: swift Scripts/test.swift TwoRoomComposerTests
//
//  1. paste:   an image pasted while typing in one composer goes to THAT composer's room.
//              Real AttachmentTextViews in one real window, the key event sent to the window
//              the way AppKit sends it (to every view, in view order).
//  2. buttons: the side pane has the paperclip and emoji buttons, bound to its own room.
//  3. pills:   a one-on-one shows only its own teammate, in the side pane and in the main
//              column, including the one-on-ones in Jason's library that had lost their flag.
//  3b. repair: on load, a room addressed to one teammate and titled "… · one on one" gets its
//              one-on-one flag back (once), so it connects only that teammate.
//  4. setting: the toggle is renamed and described as it works now; the saved key is the same.
//
// Synthetic transports only. Every routing check runs twice: on an in-memory clipboard, which
// needs nothing from the Mac, and on a private named NSPasteboard, which needs the Mac's
// pasteboard service. Where that service can't be reached (a sandbox that denies mach-lookup,
// as Silkwire's own command broker does) the suite says so, proves it with a write and
// read-back, and counts those checks as skipped, not passed. The Mac's clipboard is never
// read or changed, nothing is sent, and no panel or palette is shown.

/// A window that can be told to refuse the focus to one view, as AppKit does when the
/// field being typed in won't give it up.
private final class TRWindow: NSWindow {
    weak var refused: NSResponder?
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if let responder, responder === refused { return false }
        return super.makeFirstResponder(responder)
    }
}
/// A clipboard held in memory: a picture, files or plain text.
private final class TRMemoryBoard: NativeAttachmentPasteboard {
    var picture: NSImage?, urls: [URL] = [], text: String?
    @discardableResult func clearContents() -> Int { picture = nil; urls = []; text = nil; return 0 }
    @discardableResult func setString(_ string: String, forType: NSPasteboard.PasteboardType) -> Bool { text = string; return true }
    func availableType(from types: [NSPasteboard.PasteboardType]) -> NSPasteboard.PasteboardType? {
        if !urls.isEmpty, types.contains(.fileURL) { return .fileURL }
        if picture != nil, types.contains(.png) { return .png }
        return nil
    }
    var attachmentURLs: [URL] { urls }
    var attachmentImage: NSImage? { picture }
}

@MainActor private final class TRTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, roomID: String
    /// A room makes a transport for every seat; only the teammates in the room are connected.
    var connects = 0
    init(agent: String, roomID: String) { self.agent = agent; self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        connects += 1
        identity = saved ?? ProviderIdentity(id: "synthetic-two-room-" + UUID().uuidString.prefix(8), started: false); return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}

/// A drop, as AppKit hands it to the view under the pointer.
private final class TRDrop: NSObject, NSDraggingInfo {
    let board: NSPasteboard
    init(_ board: NSPasteboard) { self.board = board }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { board }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

@MainActor private final class TRFixture {
    let root: URL
    var store: ConversationStore!
    /// A team room, a one-on-one made by this build (flagged), a one-on-one as Jason's
    /// library holds them (same name and recipient, no flag), and a team room that happens
    /// to send to Claude alone (Jason's "Main Collab 2").
    let team: UUID, flagged: UUID, legacy: UUID, lone: UUID
    /// More rooms as Jason's library holds them: two more unflagged one-on-ones (one of
    /// them archived, with a draft), and rooms the repair must leave alone.
    let legacyEve: UUID, legacyCodex: UUID, wholeTeamTitled: UUID, teamWordTitled: UUID, unknownTitled: UUID
    /// The rooms exactly as written to disk before the store ever opened them.
    let original: [Conversation]
    final class Box { var made: [TRTransport] = [] }
    let box = Box()
    let sql: Bool

    init(sql: Bool, backgroundRoom: Bool? = true) throws {
        root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("TwoRoomComposer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(); project.name = "Synthetic Project"; project.participants = ["eve", "claude", "codex"]
        func room(_ title: String, recipient: String, focused: String? = nil) -> Conversation {
            var value = Conversation(); value.title = title; value.projectID = project.id; value.recipient = recipient; value.focusedAgent = focused
            value.messages = [Message(author: "Jason", text: title + " history", state: "sent")]
            return value
        }
        var rooms = [room("Team", recipient: "eve,claude,codex"), room("Codex · one on one", recipient: "codex", focused: "codex"),
                     room("Claude · one on one", recipient: "claude"), room("Main Collab 2", recipient: "claude"),
                     room("Eve · one on one", recipient: "eve"), room("Codex design · one on one", recipient: "codex"),
                     room("Planning · one on one", recipient: "eve,claude,codex"), room("Standup · one on one", recipient: "team"),
                     room("Guest · one on one", recipient: "nobody")]
        rooms[4].archived = true; rooms[4].draft = "an unsent thought"; rooms[5].draft = "half a sentence"
        team = rooms[0].id; flagged = rooms[1].id; legacy = rooms[2].id; lone = rooms[3].id
        legacyEve = rooms[4].id; legacyCodex = rooms[5].id; wholeTeamTitled = rooms[6].id; teamWordTitled = rooms[7].id; unknownTitled = rooms[8].id
        original = rooms; self.sql = sql
        var workspace = ConversationWorkspace(activeID: team, conversations: rooms, projects: [project]); workspace.environment = "staging"
        var data = try JSONEncoder().encode(workspace)
        // Written the way the app has always saved it: the preference key itself. nil: a library
        // saved before the setting existed, without the key (Beta 16 polish: the encoder now writes
        // the new-library default, on, so the key is taken out rather than left to it).
        var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var preferences = object["preferences"] as? [String: Any] ?? [:]
        preferences["backgroundRoom"] = backgroundRoom; object["preferences"] = preferences
        data = try JSONSerialization.data(withJSONObject: object)
        try data.write(to: root.appendingPathComponent("workspace.json"))
        store = makeStore()
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
    }
    func makeStore() -> ConversationStore {
        let environment = WorkspaceEnvironment(staging: true, library: root), box = self.box
        let value = ConversationStore(directory: root, transportFactory: { agent, roomID in
            let fake = TRTransport(agent: agent, roomID: roomID); box.made.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: sql)
        value.completionHandler = { _ in }; value.builderCompletionHandler = {}
        return value
    }
    func quitAndReopen() async throws {
        store.completionHandler = nil
        store.shutdown(); _ = await store.saveDurably()
        weak var previous = store
        store = nil
        for _ in 0..<300 { if previous == nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        store = makeStore()
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
    }
    /// Who a room connected, by the room ID the factory was given.
    func connected(_ id: UUID) -> Set<String> { Set(box.made.filter { $0.roomID == id.uuidString.lowercased() && $0.connects > 0 }.map(\.agent)) }
    /// A room as saved text, for comparing everything about it at once.
    nonisolated static func text(_ room: Conversation?) -> String {
        guard let room else { return "missing" }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(room)).map { String(decoding: $0, as: UTF8.self) } ?? "unreadable"
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<800 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Fixture timeout: " + label)
    }
    func settle() async { for _ in 0..<30 { try? await Task.sleep(for: .milliseconds(10)) } }
    /// The team room open and connected; `ids` shown beside it as live panes.
    func open(panes ids: [UUID]) async throws {
        store.connect()
        try await wait("main ready") { !self.store.connecting }
        try await show(ids)
    }
    func show(_ ids: [UUID]) async throws {
        store.showPanes(ids)
        try await wait("panes ready") { ids.allSatisfy { self.store.paneStates[$0].map { !$0.connecting } == true } }
        await settle()
    }
    func pane(_ id: UUID) -> ConversationStore.RoomPaneState? { store.paneStates[id] }
    func attachments(_ id: UUID) -> Int { store.savedConversation(id)?.draftAttachments.count ?? -1 }
    func close() async {
        if let store { store.completionHandler = nil; store.shutdown(); _ = await store.saveDurably() }
        store = nil
        try? FileManager.default.removeItem(at: root)
    }
}

@main struct TwoRoomComposerTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0, skipped = 0
        func skip(_ label: String) { skipped += 1; print("SKIP: " + label) }
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let only = ProcessInfo.processInfo.environment["SILKWIRE_TWO_ROOM_ONLY"]
        func scenario(_ label: String, sql: Bool = false, backgroundRoom: Bool? = true, _ body: (TRFixture) async throws -> Void) async {
            if let only, !label.contains(only) { return }
            print("SCENARIO: " + label)
            var fixture: TRFixture?
            do { let f = try TRFixture(sql: sql, backgroundRoom: backgroundRoom); fixture = f; try await body(f) }
            catch { check(false, label + " fixture error: " + error.localizedDescription) }
            if let fixture { await fixture.close() }
        }
        func source(_ name: String) -> String { (try? String(contentsOfFile: "Sources/Silkwire/" + name, encoding: .utf8)) ?? "" }
        let app = source("SilkwireApp.swift"), paneControls = source("RoomPaneControls.swift"), settings = source("MemorySettings.swift"), models = source("Models.swift")

        _ = NSApplication.shared
        let image = NSImage(size: NSSize(width: 40, height: 30)); image.lockFocus(); NSColor.blue.setFill(); NSRect(x: 0, y: 0, width: 40, height: 30).fill(); image.unlockFocus()
        guard let png = try? Attachment.fromImage(image) else { print("FAIL: test image"); exit(1) }
        let board = NSPasteboard(name: NSPasteboard.Name("silkwire-two-room-\(UUID())"))
        defer { board.releaseGlobally() }
        func commandV() -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9)!
        }
        /// One window holding the two composers as the app builds them: left first in view
        /// order, each named for its room, each adding to its own room in the store.
        func mount(_ f: TRFixture, left: UUID, right: UUID, board: any NativeAttachmentPasteboard = TRMemoryBoard()) -> (window: TRWindow, left: AttachmentTextView, right: AttachmentTextView, other: NSTextField) {
            let window = TRWindow(contentRect: NSRect(x: -6000, y: -6000, width: 800, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            func composer(_ room: UUID, x: CGFloat) -> AttachmentTextView {
                let field = AttachmentTextView(frame: NSRect(x: x, y: 40, width: 380, height: 150)); field.isEditable = true
                field.identifier = ComposerFocus.identifier(for: room); field.attachmentPasteboard = board
                field.addImage = { [weak store = f.store] picture in if let item = try? Attachment.fromImage(picture) { try? store?.addAttachment(item, to: room) } }
                field.addURLs = { [weak store = f.store] urls in store?.addAttachments(urls, to: room) }
                window.contentView!.addSubview(field); return field
            }
            let leftField = composer(left, x: 0), rightField = composer(right, x: 400)
            let other = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24)); window.contentView!.addSubview(other)
            return (window, leftField, rightField, other)
        }

        for sql in [false, true] {
            let kind = sql ? "SQLite" : "JSON"

            // The same routing checks on each kind of clipboard. `put` loads it; `drop` hands
            // it to one composer the way a drop does.
            enum Clip { case picture, file(URL), text(String) }
            func routing(_ f: TRFixture, _ ui: (window: TRWindow, left: AttachmentTextView, right: AttachmentTextView, other: NSTextField), on name: String, put: (Clip) -> Void, drop: (AttachmentTextView) -> Bool) async throws {
                put(.picture)
                check(ui.window.makeFirstResponder(ui.right) && ComposerFocus.focusedRoom(in: ui.window) == f.legacy, "\(name): typing in the right pane: its composer has the keyboard focus")
                check(ui.window.performKeyEquivalent(with: commandV()), "\(name): Cmd+V with a picture on the clipboard is taken")
                check(f.attachments(f.legacy) == 1, "\(name): the picture pasted while typing in the right pane lands in the right pane's room")
                check(f.attachments(f.team) == 0 && f.store.conversation.id == f.team && f.store.conversation.draftAttachments.isEmpty, "\(name): the main room's composer gets nothing")
                await f.settle()
                check(f.pane(f.legacy)?.canSubmit == true, "\(name): the right pane's Send is ready with the picture alone")

                check(ui.window.makeFirstResponder(ui.left) && ComposerFocus.focusedRoom(in: ui.window) == f.team, "\(name): typing in the left composer: it has the keyboard focus")
                check(ui.window.performKeyEquivalent(with: commandV()) && f.attachments(f.team) == 1 && f.attachments(f.legacy) == 1, "\(name): pasting there lands in the left room, and the right room gets no second copy")

                // Edit > Paste goes to the focused view through the responder chain.
                ui.window.makeFirstResponder(ui.right)
                (ui.window.firstResponder as? NSTextView)?.paste(nil)
                check(f.attachments(f.legacy) == 2 && f.attachments(f.team) == 1, "\(name): Edit > Paste goes to the focused (right) composer too")

                // A file on the clipboard follows the same rule.
                let note = f.root.appendingPathComponent("note.md"); try Data("synthetic note".utf8).write(to: note)
                put(.file(note))
                check(ui.window.performKeyEquivalent(with: commandV()) && f.attachments(f.legacy) == 3 && f.attachments(f.team) == 1, "\(name): a pasted file goes to the focused (right) composer")
                check(f.store.savedConversation(f.legacy)?.draftAttachments.last?.name == "note.md", "\(name): it is the file that was pasted")

                // A drop lands in the composer it is dropped on, whichever one has the focus.
                put(.picture)
                check(drop(ui.right) && f.attachments(f.legacy) == 4 && f.attachments(f.team) == 1, "\(name): a picture dropped on the right composer lands in the right room")
                check(drop(ui.left) && f.attachments(f.team) == 2 && f.attachments(f.legacy) == 4, "\(name): a picture dropped on the left composer lands in the left room, even while the right one has the focus")

                // No composer has the focus: no room is chosen for the picture.
                var before = (f.attachments(f.team), f.attachments(f.legacy))
                check(ui.window.makeFirstResponder(ui.other) && ComposerFocus.focusedRoom(in: ui.window) == nil, "\(name): typing in a search field: no composer has the focus")
                _ = ui.window.performKeyEquivalent(with: commandV())
                check((f.attachments(f.team), f.attachments(f.legacy)) == before, "\(name): Cmd+V with a picture while typing in a search field attaches to neither room")
                ui.window.makeFirstResponder(nil)
                _ = ui.window.performKeyEquivalent(with: commandV())
                check((f.attachments(f.team), f.attachments(f.legacy)) == before, "\(name): Cmd+V with a picture and nothing focused attaches to neither room")
                // A composer that refuses the focus doesn't take it either.
                ui.window.makeFirstResponder(ui.left); ui.window.refused = ui.right
                check(!ui.window.makeFirstResponder(ui.right) && ui.window.firstResponder === ui.left, "\(name): a composer that is refused the focus leaves it where it was")
                put(.picture)
                check(ui.window.performKeyEquivalent(with: commandV()) && f.attachments(f.team) == before.0 + 1 && f.attachments(f.legacy) == before.1, "\(name): Cmd+V then goes to the composer still being typed in (left), not the refused one")
                before.0 += 1
                ui.window.refused = nil
                // And a drop still lands where it is dropped, with the focus in no composer.
                ui.window.makeFirstResponder(ui.other)
                check(drop(ui.right) && f.attachments(f.legacy) == before.1 + 1 && f.attachments(f.team) == before.0, "\(name): a drop on the right composer still lands there with the focus in the search field")

                // Ordinary text is not ours to route: the focused field pastes it itself.
                put(.text("plain words"))
                before = (f.attachments(f.team), f.attachments(f.legacy))
                for field in [ui.right, ui.left, ui.other] as [NSView] {
                    ui.window.makeFirstResponder(field)
                    check(!ui.left.performKeyEquivalent(with: commandV()) && !ui.right.performKeyEquivalent(with: commandV()), "\(name): with text on the clipboard no composer takes Cmd+V as an attachment (focus: \(field === ui.other ? "search field" : field === ui.left ? "left" : "right"))")
                }
                check((f.attachments(f.team), f.attachments(f.legacy)) == before, "\(name): pasted text never becomes an attachment in either room")

                // Removing in the pane refreshes its Send as well.
                for item in f.store.savedConversation(f.legacy)?.draftAttachments ?? [] { f.store.removeAttachment(item.id, from: f.legacy) }
                await f.settle()
                check(f.attachments(f.legacy) == 0 && f.pane(f.legacy)?.canSubmit == false, "\(name): with its pictures removed and nothing typed, the right pane's Send is off again")

                _ = await f.store.saveDurably()
                check(f.attachments(f.team) == 3 && f.store.conversation.id == f.team, "\(name): the main room keeps its own three pictures and stays open")
            }

            await scenario("paste memory " + kind, sql: sql) { f in
                try await f.open(panes: [f.legacy])
                let memory = TRMemoryBoard()
                let ui = mount(f, left: f.team, right: f.legacy, board: memory)
                defer { ui.window.close() }
                try await routing(f, ui, on: "in-memory clipboard", put: { clip in
                    memory.clearContents()
                    switch clip { case .picture: memory.picture = image; case .file(let url): memory.urls = [url]; case .text(let words): memory.text = words }
                }, drop: { $0.consume(memory) })
            }

            await scenario("paste system " + kind, sql: sql) { f in
                // Setup evidence first: can this process use a named pasteboard at all?
                board.clearContents()
                let wrote = board.setData(png.data, forType: .png), readBack = board.data(forType: .png) == png.data
                let offered = board.availableType(from: [.png]) == .png
                print("PASTEBOARD SETUP: named NSPasteboard write accepted=\(wrote), read-back matches=\(readBack), type offered=\(offered)")
                guard wrote, readBack, offered else {
                    skip("named NSPasteboard routing (\(kind)): the Mac's pasteboard service can't be reached from this process, so a private pasteboard holds nothing. The same checks ran above on the in-memory clipboard.")
                    return
                }
                try await f.open(panes: [f.legacy])
                let ui = mount(f, left: f.team, right: f.legacy, board: board)
                defer { ui.window.close() }
                try await routing(f, ui, on: "named NSPasteboard", put: { clip in
                    board.clearContents()
                    switch clip { case .picture: board.setData(png.data, forType: .png); case .file(let url): board.writeObjects([url as NSURL]); case .text(let words): board.setString(words, forType: .string) }
                }, drop: { $0.performDragOperation(TRDrop(board)) })
            }

            await scenario("buttons " + kind, sql: sql) { f in
                try await f.open(panes: [f.flagged])
                let ui = mount(f, left: f.team, right: f.flagged)
                defer { ui.window.close() }

                // Emoji: the palette types into whatever has focus, so the pane's button
                // first gives its own composer the focus.
                ui.window.makeFirstResponder(ui.left)
                var target: AttachmentTextView?
                ComposerFocus.showEmoji(for: f.flagged, in: ui.window, palette: { target = $0 as? AttachmentTextView })
                check(target === ui.right && ui.window.firstResponder === ui.right, "the right pane's emoji button types into the right pane's composer, though the left one had the focus")
                ui.right.insertText("🙂", replacementRange: ui.right.selectedRange())
                check(ui.right.string == "🙂" && ui.left.string.isEmpty, "an emoji chosen there lands in the right composer only")
                target = nil
                ComposerFocus.showEmoji(for: f.team, in: ui.window, palette: { target = $0 as? AttachmentTextView })
                check(target === ui.left && ui.window.firstResponder === ui.left, "the main composer's emoji button types into the main composer, though the right one had the focus")
                // Jason's Mac: with no text view focused the palette only flickered. Each button
                // focuses its own composer before the palette opens, whatever had the focus.
                for (label, room, field) in [("main", f.team, ui.left), ("side pane", f.flagged, ui.right)] {
                    ui.window.makeFirstResponder(nil); target = nil
                    var focusedWhenOpened = false
                    ComposerFocus.showEmoji(for: room, in: ui.window, palette: { target = $0 as? AttachmentTextView; focusedWhenOpened = ui.window.firstResponder === field })
                    check(focusedWhenOpened && target === field, "nothing focused: the \(label) emoji button focuses its own composer before the palette opens")
                    ui.window.makeFirstResponder(ui.other); target = nil; focusedWhenOpened = false
                    ComposerFocus.showEmoji(for: room, in: ui.window, palette: { target = $0 as? AttachmentTextView; focusedWhenOpened = ui.window.firstResponder === field })
                    check(focusedWhenOpened && target === field, "focus in another field: the \(label) emoji button still opens the palette on its own composer")
                }
                ui.window.makeFirstResponder(ui.other)
                check(ComposerFocus.focusedRoom(in: ui.window) == nil, "focus in some other field is not a composer's")
                check(ComposerFocus.focus(f.flagged, in: ui.window) && ComposerFocus.focusedRoom(in: ui.window) == f.flagged, "a room's composer can be given the focus by its room")
                check(!ComposerFocus.focus(UUID(), in: ui.window) && ui.window.firstResponder === ui.right, "a room with no composer in the window changes nothing")

                // The emoji helper fails closed: no palette unless its own composer took the focus.
                ui.window.makeFirstResponder(ui.left)
                var opened = false
                check(!ComposerFocus.showEmoji(for: UUID(), in: ui.window, palette: { _ in opened = true }) && !opened && ui.window.firstResponder === ui.left, "an emoji button for a room with no composer in the window opens no palette and moves no focus")
                check(!ComposerFocus.showEmoji(for: f.flagged, in: nil, palette: { _ in opened = true }) && !opened, "with no window, no palette opens")
                ui.window.refused = ui.right
                check(!ComposerFocus.showEmoji(for: f.flagged, in: ui.window, palette: { _ in opened = true }) && !opened && ui.window.firstResponder === ui.left, "a composer that is refused the focus gets no palette, and the other room's composer is not typed into")
                ui.window.refused = nil
                check(ComposerFocus.showEmoji(for: f.flagged, in: ui.window, palette: { opened = ($0 as? AttachmentTextView) === ui.right }) && opened && ui.window.firstResponder === ui.right, "once it takes the focus again the palette opens on it")

                // Paperclip: the chosen files go to the pane's room.
                let note = f.root.appendingPathComponent("spec.md"); try Data("synthetic spec".utf8).write(to: note)
                f.store.addAttachments([note], to: f.flagged)
                await f.settle()
                check(f.attachments(f.flagged) == 1 && f.attachments(f.team) == 0 && f.store.conversation.id == f.team, "files chosen with the pane's paperclip attach to the pane's room only")
                check(f.pane(f.flagged)?.canSubmit == true, "and its Send is ready")

                check(paneControls.contains("Image(systemName: \"paperclip\")") && paneControls.contains("store.addAttachments(urls, to: room)"), "the side pane has a paperclip bound to its own room")
                check(paneControls.contains("Image(systemName: \"face.smiling\")") && paneControls.contains("ComposerFocus.showEmoji(for: room)"), "the side pane has an emoji button bound to its own room")
                check(!paneControls.contains("orderFrontCharacterPalette(nil)") && !app.contains("orderFrontCharacterPalette(nil)"), "no emoji button opens the palette on whatever happens to have the focus")
                check(app.contains("ComposerFocus.showEmoji(for: store.conversation.id)"), "the main emoji button names the main room")
                check(app.contains("RoomPaneControls(store: store, room: other.id"), "the side pane's controls are given the pane's room")
            }

            await scenario("pills " + kind, sql: sql) { f in
                try await f.open(panes: [f.legacy, f.flagged, f.lone])
                check(f.pane(f.legacy)?.pills == ["claude"], "a one-on-one from Jason's library (named and addressed to Claude, saved with no flag) shows only Claude in the side pane")
                check(f.pane(f.legacy)?.targets == ["claude"], "and Claude is its recipient")
                check(f.pane(f.flagged)?.pills == ["codex"], "a one-on-one made by this build shows only its teammate in the side pane")
                check(f.pane(f.lone)?.pills == ["eve", "claude", "codex"] && f.pane(f.lone)?.targets == ["claude"], "a team room that sends to Claude alone still offers the whole team")
                check(f.store.recipientPills == ["eve", "claude", "codex"], "the team room in the main column offers the whole team")

                f.store.toggleRecipient("claude", in: f.legacy); await f.settle()
                check(f.pane(f.legacy)?.pills == ["claude"] && f.pane(f.legacy)?.targets == ["claude"] && f.store.savedConversation(f.legacy)?.recipient == "claude", "its one pill can't be unchecked, as in any one-on-one")
                f.store.toggleRecipient("eve", in: f.lone); await f.settle()
                check(f.pane(f.lone)?.targets == ["eve", "claude"], "the team room's pills still toggle")

                // The same room shows the same pills in the main column.
                check(f.store.selectConversation(f.legacy), "the one-on-one opens in the main column")
                try await f.show([f.team, f.flagged])
                check(f.store.recipientPills == ["claude"], "in the main column it shows only Claude too")
                check(f.pane(f.team)?.pills == ["eve", "claude", "codex"], "the team room, now beside it, offers the whole team")
                check(f.store.savedConversation(f.legacy)?.focusedAgent == "claude", "it is a real one-on-one now: the flag is on the room, not guessed when drawing")
                check(f.connected(f.legacy) == ["claude"], "and it connected Claude only")

                check(app.contains("ForEach(store.recipientPills, id: \\.self)") && !app.contains("SiloIdentity.pills("), "the main column and the side pane draw pills from one rule")
            }
        }

        for sql in [false, true] {
            let kind = sql ? "SQLite" : "JSON"
            await scenario("repair " + kind, sql: sql, backgroundRoom: nil) { f in
                @MainActor func saved(_ id: UUID) -> Conversation? { f.store.savedConversation(id) }
                @MainActor func before(_ id: UUID) -> Conversation { f.original.first { $0.id == id }! }
                /// The room as first written, with only the flag added.
                @MainActor func expected(_ id: UUID, flag: String?) -> String { var room = before(id); room.focusedAgent = flag ?? room.focusedAgent; return TRFixture.text(room) }
                let repaired: [(UUID, String)] = [(f.legacy, "claude"), (f.legacyEve, "eve"), (f.legacyCodex, "codex")]
                let untouched: [(UUID, String)] = [(f.team, "the team room"), (f.lone, "a team room that sends to Claude alone"), (f.wholeTeamTitled, "a room titled one on one but addressed to the whole team"),
                                                   (f.teamWordTitled, "a room titled one on one but addressed to \"team\""), (f.unknownTitled, "a room titled one on one but addressed to nobody we know"), (f.flagged, "a one-on-one that already had its flag")]
                @MainActor func verify(_ when: String) {
                    for (id, agent) in repaired {
                        check(saved(id)?.focusedAgent == agent, when + ": \(before(id).title) has its one-on-one flag, set to " + agent)
                        check(TRFixture.text(saved(id)) == expected(id, flag: agent), when + ": nothing else about \(before(id).title) changed (title, messages, draft, recipient, archived)")
                    }
                    for (id, label) in untouched {
                        check(TRFixture.text(saved(id)) == TRFixture.text(before(id)), when + ": " + label + " is exactly as it was saved")
                    }
                }
                check(f.original.filter { $0.focusedAgent == nil && $0.title.hasSuffix("· one on one") }.count == 6 && before(f.legacy).focusedAgent == nil, "the library starts with three unflagged one-on-ones among six rooms titled that way")
                verify("first open")
                check(saved(f.legacyEve)?.archived == true && saved(f.legacyEve)?.draft == "an unsent thought" && saved(f.legacyCodex)?.draft == "half a sentence", "an archived one-on-one stays archived and drafts are kept")

                // The repair itself, alone: three rooms the first time, none the second.
                var rooms = f.original
                check(ConversationStore.restoreOneOnOneFlags(&rooms) == 3, "run on the rooms as first saved, the repair sets three flags")
                let once = rooms.map(TRFixture.text)
                check(ConversationStore.restoreOneOnOneFlags(&rooms) == 0 && rooms.map(TRFixture.text) == once, "run again, it sets none and changes nothing")

                // Saved: the next two opens find the flags and change nothing.
                try await f.quitAndReopen()
                verify("second open")
                let second = f.original.map { TRFixture.text(saved($0.id)) }
                try await f.quitAndReopen()
                verify("third open")
                check(f.original.map { TRFixture.text(saved($0.id)) } == second, "the third open changed nothing at all, in any room")
                if sql { check(f.store.storageError == nil && FileManager.default.fileExists(atPath: f.root.appendingPathComponent("SQLite Library").path), "the flags were read back from the SQLite library") }
                else {
                    let disk = try? JSONWorkspacePersister.load(from: f.root.appendingPathComponent("workspace.json"))
                    check(disk?.conversations.first { $0.id == f.legacy }?.focusedAgent == "claude" && disk?.conversations.first { $0.id == f.lone }?.focusedAgent == nil, "the flags are in workspace.json; the team room has none")
                }

                // The point of the flag: the room connects only its teammate.
                check(f.store.selectConversation(f.legacy, reconnect: false), "a repaired one-on-one opens")
                f.store.connect()
                try await f.wait("one-on-one connected") { !f.store.connecting && f.store.seats["claude"]?.state == "connected" }
                check(f.connected(f.legacy) == ["claude"], "it connects Claude only")
                check(f.store.roomParticipants == ["claude"] && f.store.recipientPills == ["claude"] && f.store.targets == ["claude"], "its team, pills and recipient are Claude alone")
                check(f.store.selectConversation(f.lone, reconnect: false), "the team room that sends to Claude alone opens")
                f.store.connect()
                try await f.wait("team connected") { !f.store.connecting && ["eve", "claude", "codex"].allSatisfy { f.store.seats[$0]?.state == "connected" } }
                check(f.connected(f.lone) == ["eve", "claude", "codex"] && f.store.recipientPills == ["eve", "claude", "codex"], "it still connects and offers the whole team")
            }
        }

        await scenario("setting saved key", backgroundRoom: true) { f in
            check(f.store.preferences.backgroundRoom && f.store.livePanes, "a library saved with the old toggle on (key backgroundRoom) still has two live rooms")
            f.store.setBackgroundRoom(false); await f.store.saveDurably()
            let saved = (try? Data(contentsOf: f.root.appendingPathComponent("workspace.json"))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            check((saved?["preferences"] as? [String: Any])?["backgroundRoom"] as? Bool == false, "turning it off is saved under the same key")
            check(!f.store.livePanes, "and the rooms stop being live")
        }
        await scenario("setting default", backgroundRoom: nil) { f in
            // Beta 16 polish: a saved library without the key keeps the old answer, off (only a new
            // library starts with it on; Beta16PolishTests covers that).
            check(!f.store.preferences.backgroundRoom && !f.store.livePanes, "a library that never had the toggle starts with it off")
        }
        if only == nil || "setting words".contains(only!) {
            print("SCENARIO: setting words")
            // Beta 16 polish: renamed "Allow multiple rooms to work simultaneously" (Jason).
            check(settings.contains("SettingsToggleRow(WorkspacePreferences.multipleRoomsTitle,") && settings.contains("isOn: Binding(get: { store.preferences.backgroundRoom }, set: { store.setBackgroundRoom($0) }))") && WorkspacePreferences.multipleRoomsTitle == "Allow multiple rooms to work simultaneously", "the toggle is named for what it does, on the same preference")
            check(!settings.contains("Let one other room keep working"), "the old name is gone from Settings")
            check(!settings.contains("Switch away from a conversation while its replies are still coming in: it keeps working in the background, with its own Stop. Two rooms can reply at once."), "the first outdated description is gone")
            check(!settings.contains("Pass, teammates responding to each other and task continuations wait until you open that room again"), "the second outdated description is gone")
            check(settings.contains("both stay live") && settings.contains("its own composer") && settings.contains("Send, Pass and Stop"), "the description says both rooms are live, each with its own composer and controls")
            check(settings.contains("Up to five rooms can reply at once") && settings.contains("Any other room still opens to read and write; only its Send waits until one finishes or you stop one."), "it still says another room's Send waits while five are replying")
            check(settings.contains("Turning this off doesn't stop anything"), "it still says turning it off stops nothing")
            // Beta 16 polish: new libraries start on (Jason); a saved library without the key still reads off.
            check(models.contains("var backgroundRoom = true") && models.contains("forKey: .backgroundRoom) ?? false"), "the stored preference is unchanged (no migration): new libraries on, saved ones as saved")
        }

        print("TwoRoomComposerTests: \(checks) checks, \(failures) failures, \(skipped) skipped\(skipped == 0 ? "" : " (named-pasteboard routing; pasteboard service unreachable)"); synthetic transports, an in-memory clipboard and a private pasteboard only")
        exit(failures == 0 ? 0 : 1)
    }
}
