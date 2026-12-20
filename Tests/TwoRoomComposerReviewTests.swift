import Foundation
import AppKit

// Independent routing checks. No system clipboard, panels, palettes or providers.
private final class ReviewImageBoard: NativeAttachmentPasteboard {
    let picture = NSImage(size: NSSize(width: 8, height: 8))
    func clearContents() -> Int { 0 }
    func setString(_ string: String, forType: NSPasteboard.PasteboardType) -> Bool { true }
    func availableType(from types: [NSPasteboard.PasteboardType]) -> NSPasteboard.PasteboardType? { types.contains(.png) ? .png : nil }
    var attachmentURLs: [URL] { [] }
    var attachmentImage: NSImage? { picture }
}
@main struct TwoRoomComposerReviewTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failures += 1 }
            print((condition ? "PASS: " : "FAIL: ") + label)
        }
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 700, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let leftRoom = UUID(), rightRoom = UUID()
        let board = ReviewImageBoard()
        let left = AttachmentTextView(frame: NSRect(x: 0, y: 40, width: 300, height: 180))
        let right = AttachmentTextView(frame: NSRect(x: 350, y: 40, width: 300, height: 180))
        let search = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 24))
        var leftImages = 0, rightImages = 0
        left.identifier = ComposerFocus.identifier(for: leftRoom)
        right.identifier = ComposerFocus.identifier(for: rightRoom)
        for field in [left, right] { field.isEditable = true; field.attachmentPasteboard = board; window.contentView!.addSubview(field) }
        window.contentView!.addSubview(search)
        left.addImage = { _ in leftImages += 1 }
        right.addImage = { _ in rightImages += 1 }
        func pasteKey() -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9)!
        }
        check(window.makeFirstResponder(right), "right composer accepts focus")
        check(window.performKeyEquivalent(with: pasteKey()) && leftImages == 0 && rightImages == 1, "window Cmd+V routes only to the focused right composer")
        check(window.makeFirstResponder(left), "left composer accepts focus")
        check(window.performKeyEquivalent(with: pasteKey()) && leftImages == 1 && rightImages == 1, "reverse focus routes only to the left composer")
        right.paste(nil)
        check(leftImages == 1 && rightImages == 2, "responder-chain paste consumes only its receiver's attachment")
        right.string = "alpha beta"; right.setSelectedRange(NSRange(location: 6, length: 4))
        var openedOnRight = false
        ComposerFocus.showEmoji(for: rightRoom, in: window, palette: { sender in
            openedOnRight = window.firstResponder === right && (sender as? AttachmentTextView) === right
        })
        check(openedOnRight && right.selectedRange() == NSRange(location: 6, length: 4), "emoji focuses its own composer and preserves its selection")
        right.insertText("X", replacementRange: right.selectedRange())
        check(right.string == "alpha X" && left.string.isEmpty, "emoji insertion replaces only the target composer's selected text")
        window.makeFirstResponder(search)
        let before = (leftImages, rightImages)
        _ = window.performKeyEquivalent(with: pasteKey())
        check(leftImages == before.0 && rightImages == before.1, "search-field focus must not attach clipboard contents to either room (inherited gap)")
        window.makeFirstResponder(nil)
        let beforeNil = (leftImages, rightImages)
        _ = window.performKeyEquivalent(with: pasteKey())
        check(leftImages == beforeNil.0 && rightImages == beforeNil.1, "no composer focus must not pick the first room (inherited gap)")
        window.makeFirstResponder(left)
        var openedForMissing = false
        ComposerFocus.showEmoji(for: UUID(), in: window, palette: { _ in openedForMissing = true })
        check(!openedForMissing && window.firstResponder === left, "an absent target must not open an emoji palette on the other room")
        check(ComposerFocus.focus(rightRoom, in: window) && ComposerFocus.focusedRoom(in: window) == rightRoom, "explicit room lookup still resolves the mounted right composer")
        print("TwoRoomComposerReviewTests: \(checks) checks, \(failures) failures")
        if failures != 0 { exit(1) }
    }
}
