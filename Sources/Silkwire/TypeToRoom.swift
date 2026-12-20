import AppKit
import SwiftUI
import WebKit

/// Beta 16 sidebar build: typing goes where you're looking (Jason's live test: a click on a room's
/// conversation highlighted the room but left the real cursor behind, so ⌘V beeped).
///
/// - A click in a typing box: AppKit puts the cursor exactly where it was clicked. Nothing here.
/// - A plain click on a room's conversation: the real cursor moves to that room's typing box,
///   back where that room's draft left off (each room remembers its own cursor). A paste, a
///   letter or anything else typed next goes there, once.
/// - A drag, a double-click or a triple-click on message text: the selection stays and keeps the
///   keyboard, so ⌘C copies it. A click that leaves text selected is left alone too.
/// - A click on a link or a button in a message: it does its own job and nothing else. Links say
///   so through the room's link handler (`noteLinkOpened`); buttons and other controls carry
///   `typeToRoomKeepsClick()`, which marks their area as no room's conversation.
///
/// The mouse event itself is never consumed or changed: the text, link or button under it gets it
/// exactly as before. The cursor moves only after AppKit has delivered the click.
@MainActor enum TypeToRoom {
    /// An invisible marker behind a room's messages (or, with `room == nil`, behind a drawer that
    /// covers rooms or a control inside the messages). It never takes a click: `hitTest` answers nil.
    final class Probe: NSView {
        var room: UUID?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override var acceptsFirstResponder: Bool { false }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { TypeToRoom.register(self) }
        }
        /// The part of the probe on screen, in its window's coordinates. Clipped to its own bounds:
        /// inside SwiftUI's drawing views `visibleRect` can come back as the whole room around it.
        var windowRect: NSRect {
            let shown = visibleRect.intersection(bounds)
            return shown.isEmpty ? .zero : convert(shown, to: nil)
        }
    }

    /// One press of the left button, from mouse down to mouse up.
    private struct Press {
        let window: ObjectIdentifier
        let room: UUID?
        let start: NSPoint
        let time: TimeInterval
        let clicks: Int
        var dragged = false
        /// The typing box that had the keyboard when the press began, if one did.
        weak var typingBox: AttachmentTextView?
    }

    private static let probes = NSHashTable<Probe>.weakObjects()
    private static var press: Press?
    private static var monitor: Any?
    private static var selectionObserver: NSObjectProtocol?
    /// When the room's link handler last opened a link (system uptime).
    private static var lastLinkOpened: TimeInterval = -1
    /// Each room's cursor in its own typing box, as the person last left it there.
    private static var cursors: [UUID: NSRange] = [:]
    /// Farther than this between press and release is a drag, not a click.
    static let dragDistance: CGFloat = 3

    static func register(_ probe: Probe) {
        probes.add(probe)
        installIfNeeded()
    }
    static func installIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) { event in
            switch event.type {
            case .leftMouseDown: mouseDown(event)
            case .leftMouseDragged: mouseDragged(event)
            case .leftMouseUp: mouseUp(event)
            case .keyDown: keyDown(event)
            default: break
            }
            return event
        }
        // A room's cursor is remembered whenever the person moves it in that room's typing box.
        selectionObserver = NotificationCenter.default.addObserver(forName: NSTextView.didChangeSelectionNotification, object: nil, queue: nil) { note in
            MainActor.assumeIsolated {
                guard let field = note.object as? AttachmentTextView, let room = ComposerFocus.room(of: field), field.window?.firstResponder === field else { return }
                cursors[room] = field.selectedRange()
            }
        }
    }

    /// The room a click at `point` (window coordinates) chose: nil when it landed outside every
    /// room's messages, on a drawer above them, or on a control inside them.
    static func room(at point: NSPoint, in window: NSWindow) -> UUID? {
        let here = probes.allObjects.filter { $0.window === window && !$0.isHiddenOrHasHiddenAncestor && $0.windowRect.contains(point) }
        if here.contains(where: { $0.room == nil }) { return nil }
        return here.compactMap(\.room).first
    }

    /// The room's link handler calls this when a click opened a link: that click did its job.
    static func noteLinkOpened() { lastLinkOpened = ProcessInfo.processInfo.systemUptime }

    static func mouseDown(_ event: NSEvent) {
        guard let window = event.window else { press = nil; return }
        press = Press(window: ObjectIdentifier(window), room: room(at: event.locationInWindow, in: window), start: event.locationInWindow,
                      time: ProcessInfo.processInfo.systemUptime, clicks: event.clickCount,
                      typingBox: (window.firstResponder as? AttachmentTextView).flatMap { ComposerFocus.room(of: $0) == nil ? nil : $0 })
        note("down \(event.locationInWindow) clicks \(event.clickCount) room \(press?.room.map { $0.uuidString.prefix(4) } ?? "none")")
    }
    static func mouseDragged(_ event: NSEvent) {
        guard var current = press, !current.dragged else { return }
        if distance(event.locationInWindow, current.start) > dragDistance { current.dragged = true; press = current }
    }
    /// A plain click ends here. The cursor moves once AppKit has delivered the release, so the text,
    /// link or button under the pointer has already done whatever it does.
    static func mouseUp(_ event: NSEvent) {
        guard let current = press, let window = event.window, ObjectIdentifier(window) == current.window else { note("up without press"); press = nil; return }
        press = nil
        note("up clicks \(event.clickCount) dragged \(current.dragged)")
        guard let room = current.room, current.clicks <= 1, event.clickCount <= 1, !current.dragged,
              distance(event.locationInWindow, current.start) <= dragDistance else { return }
        let typingBox = current.typingBox
        DispatchQueue.main.async { MainActor.assumeIsolated { settle(room: room, window: window, pressedAt: current.time, typingBox: typingBox) } }
    }

    /// After a plain click on `room`'s conversation: its typing box takes the keyboard, with the
    /// cursor where this room's draft left off. Not when the click left text selected or gave the
    /// keyboard to some other place to type. A click that opened a link did only that: the
    /// keyboard goes back to the typing box that had it (the press itself handed it to the
    /// message's text), with its cursor as it was.
    static func settle(room: UUID, window: NSWindow, pressedAt: TimeInterval, typingBox: AttachmentTextView? = nil) {
        guard lastLinkOpened < pressedAt else {
            note("settle: a link opened")
            let responder = window.firstResponder
            if let typingBox, typingBox.window === window, responder !== typingBox, !typingElsewhere(responder), !holdsSelection(responder) {
                let kept = typingBox.selectedRange()
                if window.makeFirstResponder(typingBox) { typingBox.setSelectedRange(kept) }
            }
            return
        }
        let responder = window.firstResponder
        guard !typingElsewhere(responder), !holdsSelection(responder) else { note("settle: kept by \(responder.map { "\(type(of: $0))" } ?? "nil")"); return }
        guard let field = ComposerFocus.field(for: room, in: window), field.isEditable, field.window === window else { note("settle: no typing box"); return }
        if responder === field { note("settle: already there"); return }
        let kept = field.selectedRange()
        guard window.makeFirstResponder(field) else { note("settle: refused"); return }
        note("settle: moved")
        let length = (field.string as NSString).length
        if let saved = cursors[room], NSMaxRange(saved) <= length { field.setSelectedRange(saved) }
        else if NSMaxRange(kept) <= length { field.setSelectedRange(kept) }
        // The caret shows in its own box; the room row isn't scrolled by a click.
        field.scrollRangeToVisible(field.selectedRange())
    }

    /// Text selected by the click (a drag that moved less than the drag distance, a Shift-click):
    /// the selection keeps the keyboard, so ⌘C copies it.
    static func holdsSelection(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if let text = responder as? NSTextView { return !text.isEditable && text.selectedRange().length > 0 }
        let object = responder as NSObject
        if object.responds(to: NSSelectorFromString("accessibilitySelectedText")), let selected = object.value(forKey: "accessibilitySelectedText") as? String { return !selected.isEmpty }
        return false
    }

    /// Whether the keyboard is somewhere chosen for typing that isn't a room's typing box, so a
    /// click leaves it there.
    static func typingElsewhere(_ responder: NSResponder?) -> Bool {
        if let field = responder as? AttachmentTextView { return ComposerFocus.room(of: field) == nil }
        if let text = responder as? NSTextView, text.isEditable { return true }
        var view = responder as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }

    /// A key that types text, with no Command or Control.
    static func types(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        if !event.modifierFlags.intersection([.command, .control]).isEmpty { return false }
        if event.specialKey != nil { return false }
        let characters = event.characters ?? ""
        // An Option dead key (´ before é) types nothing yet; its letter follows it.
        let typed = characters.isEmpty && event.modifierFlags.contains(.option) ? (event.charactersIgnoringModifiers ?? "") : characters
        guard !typed.isEmpty else { return false }
        return typed.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7f && !(0xF700...0xF8FF).contains(scalar.value)
        }
    }
    static func pastes(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.modifierFlags.intersection([.command, .control, .option]) == .command && event.charactersIgnoringModifiers?.lowercased() == "v"
    }

    /// Typing or pasting into a room's typing box that is partly off screen (a room beside the
    /// window's edge) brings it into view first. Nothing else about the key changes.
    static func keyDown(_ event: NSEvent) {
        guard types(event) || pastes(event), let window = event.window ?? NSApp.keyWindow,
              let field = window.firstResponder as? AttachmentTextView, ComposerFocus.room(of: field) != nil else { return }
        reveal(field)
    }

    /// Brings a typing box into view: its own caret first, then every scroll view around it (the
    /// row of rooms). The messages' own scroll view isn't around it, so the reading position stays.
    static func reveal(_ field: NSTextView) {
        field.scrollRangeToVisible(field.selectedRange())
        var view: NSView = field.enclosingScrollView ?? field
        while let outer = view.enclosingScrollView {
            view.scrollToVisible(view.bounds)
            view = outer
        }
    }

    private static func distance(_ a: NSPoint, _ b: NSPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    #if SILKWIRE_TEST_HARNESS
    nonisolated(unsafe) static var trace: ((String) -> Void)?
    static func note(_ line: @autoclosure () -> String) { trace?(line()) }
    #else
    @inline(__always) static func note(_ line: @autoclosure () -> String) {}
    #endif
    #if SILKWIRE_TEST_HARNESS
    static func reset() { press = nil; cursors = [:]; lastLinkOpened = -1 }
    static var probeCount: Int { probes.allObjects.count }
    static func probes(in window: NSWindow) -> [Probe] { probes.allObjects.filter { $0.window === window } }
    static func cursor(for room: UUID) -> NSRange? { cursors[room] }
    #endif
}

/// Put behind a room's messages (`room`) or a drawer over rooms (nil). Draws nothing and takes
/// no clicks.
struct TypeToRoomProbe: NSViewRepresentable {
    var room: UUID?
    func makeNSView(context: Context) -> TypeToRoom.Probe {
        let probe = TypeToRoom.Probe()
        probe.room = room
        return probe
    }
    func updateNSView(_ probe: TypeToRoom.Probe, context: Context) { probe.room = room }
}

extension View {
    /// A control inside a room's messages (a button, a question's choices, a picture, a folded
    /// line): a click here does its own job only and never moves the cursor to the typing box.
    func typeToRoomKeepsClick() -> some View { background(TypeToRoomProbe(room: nil)) }
}
