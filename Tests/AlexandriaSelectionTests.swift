import SwiftUI
import AppKit

// Send mouse and key events only to this private window. Never use the user's
// clipboard, open a browser or create a library.
private final class SelectionWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

@main struct AlexandriaSelectionTests {
    @MainActor static func main() throws {
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window required") }
        NSApp.setActivationPolicy(.prohibited)
        let id = UUID()
        let names = ["Mercury", "Venus", "Mars", "Jupiter", "Saturn"]
        let five = names.map { "• " + $0 }.joined(separator: "\n")
        let url = URL(string: Alexandria.pageLink(id: UUID()))!
        var opened: [URL] = []
        let code = "let x = 5\n    print(x)"
        let notes = (1...100).map { "Note \($0) in the log." }
        let source = """
        ## Planets
        \(names.map { "- " + $0 }.joined(separator: "\n"))

        Read [the guide](\(url.absoluteString)) today.
        ~~~
        \(code)
        ~~~
        Café 👩‍💻 **after** code.
        <!-- hidden -->

        A final ligature fi

        \(notes.joined(separator: "\n\n"))
        """
        let root = HStack {
            Text("Sidebar").frame(width: 120)
            ScrollView {
                VStack(alignment: .leading) {
                    Text("Journal").customAttribute(PageSpan("Journal"))
                    MessageMarkdown(source: source, libraryLinks: true, pageSelection: true)
                }.pageSelection(id)
            }
        }
        .environment(\.openURL, OpenURLAction { opened.append($0); return .handled })
        .frame(width: 800, height: 580)
        let host = NSHostingView(rootView: root)
        let window = SelectionWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 580),
                                     styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        func pump(_ seconds: Double) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
            host.layoutSubtreeIfNeeded()
        }
        pump(0.35)
        func find(_ parent: NSView) -> PageSelectionView? {
            if let page = parent as? PageSelectionView { return page }
            for child in parent.subviews { if let page = find(child) { return page } }
            return nil
        }
        guard let view = find(host) else { throw nativeFailure("Missing selection surface") }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        view.pasteboard = board

        func point(_ text: String, end: Bool = false) -> CGPoint {
            let range = (view.text as NSString).range(of: text)
            let index = end ? NSMaxRange(range) - 1 : range.location
            let rect = view.glyphs.first { NSLocationInRange(index, $0.range) }!.box
            return CGPoint(x: rect.minX + rect.width * (end ? 0.8 : 0.2), y: rect.midY)
        }
        func send(_ type: NSEvent.EventType, _ point: CGPoint) {
            let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            window.sendEvent(event)
        }
        func command(_ key: String) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
                keyCode: key == "a" ? 0 : 8)!
            precondition(window.firstResponder === view && window.performKeyEquivalent(with: event))
        }
        func check(_ expected: String) {
            board.clearContents()
            command("c")
            let destination = NSTextView()
            destination.isRichText = false
            precondition(destination.readSelection(from: board, type: .string))
            precondition(destination.string == expected && board.types?.contains(.rtf) == false)
            print("PASS plain text paste, \(expected.count) characters")
        }
        func drag(_ from: CGPoint, _ to: CGPoint) {
            send(.leftMouseDown, from)
            send(.leftMouseDragged, to)
            send(.leftMouseUp, to)
        }
        drag(point("Planets"), point("Saturn", end: true))
        check("Planets\n" + five)
        drag(point("after", end: true), point("the guide"))
        check("the guide today.\n" + code + "\nCafé 👩‍💻 after")
        drag(point("the guide"), point("guide", end: true))
        check("the guide")
        precondition(opened.isEmpty)
        send(.leftMouseDown, point("guide"))
        send(.leftMouseUp, point("guide"))
        pump(0.1)
        precondition(opened == [url])
        drag(point("A final"), point("ligature fi", end: true))
        check("A final ligature fi")
        command("a")
        check("Journal\nPlanets\n" + five + "\nRead the guide today.\n" + code
              + "\nCafé 👩‍💻 after code.\nA final ligature fi\n" + notes.joined(separator: "\n"))
        let end = point("Note 40 in", end: true)
        send(.leftMouseDown, point("1 in the log"))
        for _ in 0..<100 where end.y > view.visibleRect.maxY - 20 {
            send(.leftMouseDragged, CGPoint(x: 100, y: view.visibleRect.maxY + 24))
            pump(0.025)
        }
        precondition(view.visibleRect.minY > 0 && view.visibleRect.contains(end))
        send(.leftMouseDragged, end)
        send(.leftMouseUp, end)
        check((["1 in the log."] + notes[1..<39] + ["Note 40 in"]).joined(separator: "\n"))
    }
}
