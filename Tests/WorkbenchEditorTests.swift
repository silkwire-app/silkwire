import AppKit
import SwiftUI

@main struct WorkbenchEditorTests {
    @MainActor static func main() throws {
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen rules unavailable") }
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("WorkbenchEditor-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let colors: [Color] = [.blue, .green, .purple, .pink]
        let urls = try colors.enumerated().map { index, color in
            let snapshot = ImageRenderer(content: color.frame(width: 64, height: 48))
            guard let image = snapshot.cgImage, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw nativeFailure("Fixture image could not render")
            }
            let url = base.appendingPathComponent("sample-\(index + 1).png")
            try png.write(to: url)
            return url
        }
        let bad = base.appendingPathComponent("unreadable.png")
        try Data("not an image".utf8).write(to: bad)

        for theme in [ThemeChoice.parchment, .midnight] {
            let appearance = NSAppearance(named: theme == .parchment ? .aqua : .darkAqua)
            NSApplication.shared.appearance = appearance
            let project = UUID(), room = UUID()
            let file = FeatureBoardFile(root: base.appendingPathComponent("Features"), projectID: project)
            let service = FeaturesService(file: file) {
                FeatureHostContext(participants: ["claude"], rooms: [room], discussionExists: { _ in false },
                                   tasks: { _ in [] }, receipt: { _, _ in nil }, review: { _, _ in [:] })
            }

            let input = Draft()
            let view = NSHostingView(rootView: TextFixture(draft: input))
            view.appearance = appearance
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 100),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.contentView = view
            defer { window.close() }
            view.frame = NSRect(x: 0, y: 0, width: 380, height: 100)
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            guard let editor = findEditor(view), !window.isVisible, !NSApplication.shared.isActive else {
                throw nativeFailure("Native Workbench editor did not mount offscreen")
            }
            editor.insertText("First check", replacementRange: editor.selectedRange())
            guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, characters: "\r",
                                            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else {
                throw nativeFailure("Could not construct synthetic Return key")
            }
            editor.interpretKeyEvents([key])
            editor.insertText("Second check", replacementRange: editor.selectedRange())
            guard editor.string == "First check\nSecond check", input.text == editor.string, try service.read().items.isEmpty else {
                throw nativeFailure("Return did not add a line to the draft")
            }

            let pick1 = FeatureScreenshotImport.load([urls[0]], into: file, existing: [])
            let pick2 = FeatureScreenshotImport.load([bad, urls[1]], into: file, existing: pick1.added)
            guard pick1.added.count == 1, pick2.added.count == 1,
                  pick2.failures.count == 1, pick2.failures[0].contains("unreadable.png"), pick2.failures[0].contains("can’t be read") || pick2.failures[0].contains("can't be read") else {
                throw nativeFailure("A bad file should be named and the good file from that pick should survive. \(pick2.failures)")
            }
            let item = FeatureItem(title: "New session", description: "Start a new session in this room.",
                                   acceptanceCriteria: FeatureItem.lines(input.text), owner: "claude",
                                   blocker: "Provider list pending\nWaiting for an intake sample", screenshots: pick1.added + pick2.added)
            let saved = try service.save(.init(expectedRevision: 0, item: item, reason: "Save work"), actor: "Jason", roomID: room)
            let id = saved.items[0].id
            let third = FeatureScreenshotImport.load([urls[2]], into: file, existing: saved.items[0].screenshots ?? [])

            // Simulate a peer revision while the drawer's picker is open. Direct attach merges
            // into the current card, so it neither replays an old draft nor erases the peer edit.
            var amended = saved.items[0]; amended.description = "Peer clarified the brief."
            _ = try service.save(.init(expectedRevision: saved.revision, item: amended, reason: "Clarified"), actor: "claude", roomID: room)
            let (_, rejected) = try service.attachScreenshots(third.added, to: id, roomID: room)
            let reopened = try FeatureBoardFile(root: file.root, projectID: project).read()
            guard let card = reopened.items.first,
                  card.acceptanceCriteria == ["First check", "Second check"], card.screenshots?.count == 3,
                  card.description == amended.description, rejected.isEmpty,
                  reopened.waitingReasons(for: card) == ["Provider list pending", "Waiting for an intake sample"],
                  card.owner == "claude" else {
                throw nativeFailure("Checks, blockers, screenshots or peer edits did not survive reopening")
            }
            let fourth = FeatureScreenshotImport.load([urls[3]], into: file, existing: [])
            let (_, duplicates) = try service.attachScreenshots(third.added + fourth.added, to: id, roomID: room)
            let final = try file.read()
            guard final.items[0].screenshots?.count == 4,
                  duplicates.count == 1, duplicates[0].contains("sample-3.png") else {
                throw nativeFailure("A rejected duplicate should not discard another valid image")
            }
            for reference in card.screenshots ?? [] { _ = try file.screenshot(reference) }
            print("PASS \(theme.rawValue): Return adds a second check, a bad pick retains the good image, and direct attach preserves the third screenshot and both blockers after reopening")
        }
    }

    @MainActor private static func findEditor(_ view: NSView) -> WorkbenchTextView? {
        if let editor = view as? WorkbenchTextView { return editor }
        return view.subviews.lazy.compactMap { findEditor($0) }.first
    }
}

private final class Draft: ObservableObject {
    @Published var text = ""
}

private struct TextFixture: View {
    @ObservedObject var draft: Draft
    var body: some View {
        WorkbenchMultiline(label: "How we’ll know it’s right", placeholder: "Write one check per line", text: $draft.text, height: 58)
    }
}
