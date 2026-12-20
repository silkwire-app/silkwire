import AppKit
import SwiftUI
import Foundation

// Beta 17, quiet the machinery, on screen: web cards (desktop and phone pictures, steps, blocked
// requests, a failed check), a reply's closed Details and collapsed repeated text, in Midnight,
// Parchment and Phosphor. One real (offscreen) room window, a synthetic library with no connection to
// anything. What is on the page is read from the window's accessibility tree; Details is opened with a
// posted click. Every message is in the form Silkwire has saved since Beta 16, so the file runs on both.
//
// Disclosed stand-ins: the offscreen window accepts the first click and calls itself key; the pictures
// are drawn here. SILKWIRE_QUIET_SHOTS=<folder> saves what it sees.

final class QuietHost<Content: View>: NSHostingView<Content> { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }
final class QuietWindow: NSWindow {
    var key = false, pointer = NSPoint.zero
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var isKeyWindow: Bool { key || super.isKeyWindow }
    override var isMainWindow: Bool { key || super.isMainWindow }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
}

@MainActor final class QuietNobody: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { throw nativeFailure("Synthetic: nobody is connected") }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Synthetic: nobody is connected") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}
@MainActor final class QuietStage {
    let root: URL, store: ConversationStore, host: QuietHost<AnyView>, window: QuietWindow, theme: ThemeChoice
    private var number = 100
    init(_ messages: [Message], theme: ThemeChoice, height: CGFloat = 1000) throws {
        self.theme = theme
        root = SilkwireTemporary.directory.appendingPathComponent("quiet-window-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Breakroom"; room.recipient = "codex"; room.roomMembers = project.participants; room.messages = messages
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: {
            var p = WorkspacePreferences(); p.reduceMotion = true; p.completionChime = false; p.grok.created = false; p.chimeIn = false; p.autoScrollReplies = true; return p
        }())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        store = ConversationStore(directory: root, transportFactory: { _, _ in QuietNobody() }, environment: env, workspaceSandbox: env, sqlite: false)
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        SilkwireDefaults.store.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(theme.rawValue, forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()
        let look = AppearanceFollow.shared.nsAppearance
        NSApplication.shared.appearance = look
        host = QuietHost(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, AppearanceFollow.shared.scheme)))
        host.appearance = look; host.frame = NSRect(x: 0, y: 0, width: 1180, height: height)
        window = QuietWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = look
        window.contentView = host; window.orderFront(nil); window.makeKey(); window.becomeKey(); window.key = true
        pump(1.2)
    }
    func close() { store.shutdown(); window.orderOut(nil); window.contentView = nil; window.close(); try? FileManager.default.removeItem(at: root) }
    func pump(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.004), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        } while Date() < end
    }
    /// Everything the page says, with where it is (window points), top to bottom.
    func page() -> [(text: String, frame: NSRect)] {
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
        var out: [(String, NSRect)] = []
        func walk(_ node: NSObject, _ depth: Int) {
            guard depth < 90 else { return }
            let frame = (node.responds(to: NSSelectorFromString("accessibilityFrame")) ? (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue : nil) ?? .zero
            for key in ["accessibilityLabel", "accessibilityValue"] where node.responds(to: NSSelectorFromString(key)) {
                let value = node.value(forKey: key)
                if let text = (value as? String) ?? (value as? NSAttributedString)?.string, !text.isEmpty { out.append((text, window.convertFromScreen(frame))) }
            }
            for child in node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] { walk(child, depth + 1) }
        }
        walk(host, 0)
        return out
    }
    func says(_ words: String) -> Bool { page().contains { $0.text.contains(words) } }
    func place(_ words: String) -> NSRect? { page().first { $0.text.contains(words) && $0.frame.width > 0 && $0.frame.height > 0 }?.frame }
    private func mouse(_ type: NSEvent.EventType, _ at: NSPoint) {
        window.pointer = at; if type == .leftMouseDown { number += 1 }
        if let event = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                          eventNumber: number, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) { NSApp.postEvent(event, atStart: false) }
    }
    /// Clicks the triangle of the `index`th Details, counted from the top of the page.
    func openDetails(_ index: Int = 0) -> Bool {
        var seen: [NSRect] = []
        for item in page() where item.text == "Details" && item.frame.height > 0 && !seen.contains(where: { abs($0.midY - item.frame.midY) < 6 }) { seen.append(item.frame) }
        seen.sort { $0.midY > $1.midY }
        guard seen.indices.contains(index) else { return false }
        // The label may be the words alone or the whole row; the triangle is at the left of either.
        for x in [seen[index].minX + 5, seen[index].minX - 8, seen[index].minX + 20] {
            let before = page().count, at = NSPoint(x: x, y: seen[index].midY)
            window.makeKey(); window.becomeKey()
            mouse(.mouseMoved, at); pump(0.05); mouse(.leftMouseDown, at); pump(0.05); mouse(.leftMouseUp, at); pump(0.7)
            if page().count > before { return true }
        }
        return false
    }
    func picture() -> NSBitmapImageRep? {
        guard window.frame.maxX < 0, !NSApp.isActive, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep); return rep
    }
    func shot(_ name: String) {
        guard let folder = ProcessInfo.processInfo.environment["SILKWIRE_QUIET_SHOTS"], let rep = picture() else { return }
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? rep.representation(using: .png, properties: [:])?.write(to: url.appendingPathComponent(theme.rawValue + "-" + name + ".png")); print("SHOT " + theme.rawValue + "-" + name)
    }
    /// How far the darkest and lightest points of a place are apart (0 to 1): words that can be read.
    func contrast(_ frame: NSRect?) -> Double {
        guard let frame, let rep = picture() else { return 0 }
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        var low = 1.0, high = 0.0
        for x in Int(frame.minX * scale)..<Int(frame.maxX * scale) { for y in Int((host.bounds.height - frame.maxY) * scale)..<Int((host.bounds.height - frame.minY) * scale) {
            guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            let light = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent; low = min(low, light); high = max(high, light)
        } }
        return high - low
    }
}

@main struct QuietMachineryWindowTests {
    @MainActor static func drawn(_ size: NSSize, _ words: String) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(red: 0.09, green: 0.35, blue: 0.55, alpha: 1).setFill(); NSRect(origin: .zero, size: size).fill()
        NSColor(red: 0.95, green: 0.75, blue: 0.2, alpha: 1).setFill(); NSRect(x: 0, y: size.height - 90, width: size.width, height: 90).fill()
        words.draw(at: NSPoint(x: 24, y: size.height / 2), withAttributes: [.font: NSFont.systemFont(ofSize: 40, weight: .bold), .foregroundColor: NSColor.white])
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }
    static let sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    @MainActor static func card(_ viewport: String, steps: [[String: Any]] = [], blocked: [String] = [], error: String? = nil) -> Message {
        let phone = viewport == "mobile"
        let result: [String: Any] = error.map { ["ok": false, "error": $0, "requestedURL": "https://silkwire.si/"] } ?? [
            "ok": true, "finalURL": "https://silkwire.si/", "requestedURL": "https://silkwire.si/", "title": "Silkwire — You and your agents. Connected.", "httpStatus": 200, "viewport": viewport,
            "steps": steps, "blocked": blocked, "screenshotSha256": sha]
        return ConversationStore.webInspectionMessage(result, agent: "codex", id: UUID().uuidString, screenshot: error == nil ? drawn(phone ? NSSize(width: 390, height: 844) : NSSize(width: 1280, height: 800), phone ? "Phone" : "Desktop page") : nil)
    }
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let first = "Codex inspected", address = "https://silkwire.si/", second = "Title: Silkwire — You and your agents. Connected. · HTTP 200 · "
        let privateLine = "Fresh private browser session", steps: [[String: Any]] = [["step": 1, "ok": true, "clicked": "Pricing"], ["step": 2, "ok": false, "error": "No element matches the selector."]]
        let blocked = ["POST fetch https://tracker.example/collect", "beacon https://tracker.example/b"]
        func ask(_ words: String) -> Message { Message(author: "Jason", text: words, state: "sent") }

        for theme in [ThemeChoice.midnight, .parchment, .phosphor] {
            let name = theme.title
            // Web cards.
            for viewport in ["desktop", "mobile"] {
                let stage = try QuietStage([ask("Look at the site."), card(viewport, steps: steps, blocked: blocked)], theme: theme)
                let lead = stage.place(second + viewport)
                check(stage.says(first) && stage.says(address) && lead != nil, "\(name), \(viewport): the first two lines, word for word")
                check(!stage.says(privateLine) && !stage.says("Step 1") && !stage.says("Blocked (did not happen)") && !stage.says("SHA-256") && !stage.says("tracker.example"), "\(name), \(viewport): steps, blocked requests, the private-session line and the checksum are closed away")
                check(stage.says("Open web inspection image") || stage.says("Open inspection image"), "\(name), \(viewport): the picture")
                if let lead, let image = stage.place("Open web inspection image") ?? stage.place("Open inspection image"), let details = stage.place("Details") {
                    check(lead.midY > image.midY && image.midY > details.midY, "\(name), \(viewport): the lines, then the picture, then Details")
                } else { check(false, "\(name), \(viewport): the lines, then the picture, then Details") }
                check(stage.contrast(lead) > 0.45 && stage.contrast(stage.place("Details")) > 0.25, "\(name), \(viewport): both can be read (\(String(format: "%.2f, %.2f", stage.contrast(lead), stage.contrast(stage.place("Details")))))")
                stage.shot("card-" + viewport)
                let opened = stage.openDetails()
                check(opened && stage.says(privateLine) && stage.says("SHA-256 0123456789abcdef") && stage.says("Step 1: ok · Pricing") && stage.says("Step 2: failed") && stage.says("tracker.example/collect"), "\(name), \(viewport): a click on Details shows all of it")
                check(stage.says(second + viewport), "\(name), \(viewport): and the two lines stay")
                stage.shot("card-" + viewport + "-open"); stage.close()
            }
            // A failed check beside a good one, a reply with its Details, and repeated text.
            var reply = Message(author: "Codex", text: "definitions?\n\nThe page defines both words in its second section.", state: "completed")
            reply.workspaceNotice = "The request needs valid JSON with an action. Send one request like <<READ_PROJECT {\"action\":\"read\",\"folderId\":\"ID\",\"path\":\"file.md\"}>>"
            let ran = Message(author: "Claude", text: "It is in the second section, as Codex says" + String(repeating: ".", count: 3000), state: "interrupted")
            let stage = try QuietStage([ask("What does the page say?"), card("desktop", error: "The page did not finish loading within 20 seconds."), reply, ran, ask("Thanks.")], theme: theme)
            check(!stage.says("did not finish loading") && !stage.says("Not inspected"), "\(name): a failed check has no card")
            check(stage.says("The page defines both words") && !stage.says("definitions?") && !stage.says("valid JSON") && !stage.says("READ_PROJECT"), "\(name): the reply shows its answer, without the leftover word or the notice")
            check(stage.says("as Codex says…") && !stage.says("........"), "\(name): repeated text is collapsed")
            check(stage.says("Thanks."), "\(name): the next message is on the same page")
            stage.shot("reply")
            check(stage.openDetails() && stage.says("definitions?") && stage.says("valid JSON"), "\(name): the reply's Details has both")
            stage.shot("reply-open"); stage.close()
        }
        // Find still reaches everything that was saved on a card.
        do {
            let stage = try QuietStage([ask("Look at the site."), card("desktop", steps: steps, blocked: blocked)], theme: .midnight)
            check(SearchHit.find(in: stage.store.conversation.messages, query: "tracker.example").count == 2, "Find matches a blocked request in a card")
            stage.close()
        }
        print("QuietMachineryWindowTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
