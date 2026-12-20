import AppKit
import SwiftUI
import Foundation

// Beta 16 must-fix, item 3: links to files. Clicked with posted mouse events in one real (offscreen)
// room window; SwiftUI finds the link and opens it, nothing here calls the app's link handler.
// Ariadne's page is the inert one tests get, so this shows what Ariadne was asked to open and what
// the room says; FileLinksWebKitTests shows the real page and what it can't load.
// Synthetic library, shared folder and outside files, all made here. No provider.
//
// The disclosed stand-ins are MessageLinksReproTests': the hosting view takes the first click, and
// the window reports itself key. Any address handed to the Mac is recorded, never opened.
//
// SILKWIRE_REPLIES_SHOTS=<folder> saves pictures.

@MainActor final class FileLinksTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { throw nativeFailure("fixture never connects") }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}
final class FileLinksHost<Content: View>: NSHostingView<Content> { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }
final class FileLinksWindow: NSWindow {
    var key = false
    var pointer = NSPoint.zero
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var isKeyWindow: Bool { key || super.isKeyWindow }
    override var isMainWindow: Bool { key || super.isMainWindow }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
}
enum FileLinksNoOpen {
    nonisolated(unsafe) static var opened: [String] = []
    static func install() -> Bool {
        func swap(_ a: Selector, _ b: Selector) -> Bool {
            guard let o = class_getInstanceMethod(NSWorkspace.self, a), let r = class_getInstanceMethod(NSWorkspace.self, b) else { return false }
            method_exchangeImplementations(o, r); return true
        }
        return swap(#selector(NSWorkspace.open(_:) as (NSWorkspace) -> (URL) -> Bool), #selector(NSWorkspace.files_open(_:)))
            && swap(#selector(NSWorkspace.activateFileViewerSelecting(_:)), #selector(NSWorkspace.files_reveal(_:)))
    }
}
extension NSWorkspace {
    @objc func files_open(_ url: URL) -> Bool { FileLinksNoOpen.opened.append(url.absoluteString); return true }
    @objc func files_reveal(_ urls: [URL]) { FileLinksNoOpen.opened += urls.map(\.absoluteString) }
}

@main struct FileLinksTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard FileLinksNoOpen.install() else { throw nativeFailure("Could not keep addresses inside the test") }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_REPLIES_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }

        // MARK: Files
        let fm = FileManager.default
        let base = URL(fileURLWithPath: SilkwireTemporary.directory.path).resolvingSymlinksInPath().appendingPathComponent("file-links-" + UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let shared = base.appendingPathComponent("Report"), second = base.appendingPathComponent("Second"), outside = base.appendingPathComponent("Outside"), library = base.appendingPathComponent("Library")
        for folder in [shared.appendingPathComponent("pages"), shared.appendingPathComponent(".git"), shared.appendingPathComponent("design-tokens"), second, outside, library] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        func put(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
        let page = shared.appendingPathComponent("pages/My report.html")
        try put("<h1>Report</h1>", page); try put("<h1>Second</h1>", second.appendingPathComponent("index.html"))
        try put("#!/bin/sh\nopen /Applications\n", shared.appendingPathComponent("run.command")); chmod(shared.appendingPathComponent("run.command").path, 0o755)
        try put("struct A {}\n", shared.appendingPathComponent("A.swift")); try put("let a: number = 1\n", shared.appendingPathComponent("a.ts"))
        try put("a{}", shared.appendingPathComponent("design-tokens/colors.css")); try put("{\"k\":1}", shared.appendingPathComponent("api-secrets.json")); try put("x=1", shared.appendingPathComponent(".env")); try put("ref", shared.appendingPathComponent(".git/HEAD"))
        try Data([0x50, 0x4B, 3, 4, 0, 0, 0, 0]).write(to: shared.appendingPathComponent("bundle.zip"))
        try put("outside", outside.appendingPathComponent("private.html"))
        try fm.createSymbolicLink(at: shared.appendingPathComponent("way-out.html"), withDestinationURL: outside.appendingPathComponent("private.html"))
        try fm.createSymbolicLink(at: shared.appendingPathComponent("inside.html"), withDestinationURL: page)
        try fm.createSymbolicLink(at: outside.appendingPathComponent("way-in.html"), withDestinationURL: page)
        try fm.createSymbolicLink(at: shared.appendingPathComponent("plain.txt"), withDestinationURL: shared.appendingPathComponent(".env"))
        func grant(_ url: URL) throws -> ProjectFolder {
            ProjectFolder(name: url.lastPathComponent, path: url.path, bookmark: try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
        }
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude"]; project.autoPlaceholder = false
        project.folders = [try grant(shared), try grant(second)]
        let env = WorkspaceEnvironment(staging: true, library: library)

        // MARK: The rule itself
        func outcome(_ url: URL, _ project: Project?) -> String {
            switch ProjectFileLink.resolve(url, in: project, environment: env) { case .success(let p): return "open " + p.folder.lastPathComponent + p.address; case .failure(let r): return r.reason }
        }
        func ask(_ name: String, _ from: URL? = nil) -> String { outcome((from ?? shared).appendingPathComponent(name), project) }
        let outsideReason = "It's outside the folders shared with “Silkwire”."
        check(ask("pages/My report.html") == "open Report/pages/My%20report.html", "a page in a shared folder opens (\(ask("pages/My report.html")))")
        check(outcome(URL(string: page.absoluteString + "?v=2#part")!, project) == "open Report/pages/My%20report.html?v=2#part", "with its own query and place in the page")
        check(outcome(URL(string: page.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!)!, project) == "open Report/pages/My%20report.html", "a plain absolute path is the same link")
        check(ask("index.html", second) == "open Second/index.html", "any of the Project's shared folders counts")
        check(ask("private.html", outside) == outsideReason, "a file outside every shared folder is refused")
        check(ask("way-out.html") == outsideReason, "so is a symbolic link in the folder that leads outside")
        check(ask("inside.html") == "open Report/pages/My%20report.html" && ask("way-in.html", outside) == "open Report/pages/My%20report.html", "a symbolic link that ends inside opens the file it leads to")
        check(outcome(URL(string: "file://" + shared.path + "/../Outside/private.html")!, project) == outsideReason && outcome(URL(string: "file://" + shared.path + "/%2e%2e/Outside/private.html")!, project) == outsideReason, "“../” out of the folder is refused, plain or encoded")
        check(outcome(URL(string: "file://" + shared.path + "-other/x.html")!, project) == "There's no file there any more.", "a folder whose name only starts the same isn't this one")
        check(outcome(URL(fileURLWithPath: "/etc/hosts"), project) == outsideReason, "a system file is refused")
        check(ask("gone.html") == "There's no file there any more.", "a file that's gone is refused")
        check(ask("pages") == "That's a folder, not a file.", "a folder is refused")
        check([ask(".env"), ask(".git/HEAD"), ask("plain.txt")].allSatisfy { $0 == AriadneFolder.refusedHidden }, "hidden files are refused, by name or through a link with an ordinary one")
        check(ask("api-secrets.json") == ProjectFileLink.protectedFile && ask("design-tokens/colors.css") == "open Report/design-tokens/colors.css", "files that may hold keys are refused; design tokens aren't")
        check(ask("bundle.zip") == "Ariadne can't show this kind of file.", "an archive is refused, not handed on")
        check(["run.command", "A.swift", "a.ts"].allSatisfy { ask($0) == "open Report/" + $0 }, "scripts and source open, to be read")
        for name in ["run.command", "A.swift", "a.ts"] {
            let fd = open(shared.appendingPathComponent(name).path, O_RDONLY); defer { close(fd) }
            check(ProjectFileLink.documentType(shared.appendingPathComponent(name).path, fd: fd).hasPrefix("text/"), "\(name) is shown as text (\(ProjectFileLink.documentType(shared.appendingPathComponent(name).path, fd: fd)))")
        }
        check(outcome(page, nil).contains("no Project"), "a room with no Project opens no file")
        check(outcome(URL(string: "file://server" + page.path)!, project) == "That isn't a readable file address.", "a file on another computer is refused")
        var elsewhere = Project(); elsewhere.name = "Other"; elsewhere.folders = [try grant(second)]
        check(outcome(page, elsewhere) == "It's outside the folders shared with “Other”.", "another Project's shared folder doesn't count")
        let inline = MessageMarkdown(source: "", fileLinks: true), elsewhereText = MessageMarkdown(source: "")
        func links(_ view: MessageMarkdown, _ text: String) -> [String] { view.inline(text).runs.compactMap { $0.link?.absoluteString } }
        check(links(inline, "[a](file:///tmp/a.html) [b](/tmp/b.html) [c](vscode://x) [d](javascript:1) [e](mailto:a@b.c) [f](https://a.b)") == ["file:///tmp/a.html", "/tmp/b.html", "https://a.b"], "only file and web links are links in a room")
        check(links(elsewhereText, "[a](file:///tmp/a.html) [b](/tmp/b.html)").isEmpty, "in Alexandria and Builder reports a file link is still plain text")

        // MARK: The room
        var room = Conversation(); room.projectID = project.id; room.title = "Breakroom"; room.recipient = "claude"; room.roomMembers = project.participants
        for n in 0..<6 { room.messages.append(Message(author: n % 2 == 0 ? "Jason" : "Claude", text: "Earlier \(n).", state: n % 2 == 0 ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(n - 60) * 60))) }
        let listed: [(String, URL)] = [("the report", page), ("the outside page", outside.appendingPathComponent("private.html")), ("the way out", shared.appendingPathComponent("way-out.html")),
                                       ("the script", shared.appendingPathComponent("run.command")), ("the missing page", shared.appendingPathComponent("gone.html"))]
        room.messages.append(Message(author: "Claude", text: listed.map { "Open [\($0.0)](\($0.1.absoluteString)) to read it." }.joined(separator: "\n\n"), state: "completed", createdAt: Date(timeIntervalSinceNow: -120)))
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: { var p = WorkspacePreferences(); p.reduceMotion = true; p.completionChime = false; p.grok.created = false; return p }())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let store = ConversationStore(directory: library, transportFactory: { _, _ in FileLinksTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        SilkwireDefaults.store.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved(); NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        var pages: [AriadneInertPage] = []
        AriadneBrowser.testFolderPageFactory = { _ in let page = AriadneInertPage(); pages.append(page); return page }
        let host = FileLinksHost(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua); host.frame = NSRect(x: 0, y: 0, width: 1700, height: 900)
        let window = FileLinksWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host; window.orderFront(nil); window.makeKey(); window.becomeKey(); window.key = true
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func pump(_ seconds: Double) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            } while Date() < end
        }
        pump(1)
        check(window.frame.maxX < 0 || window.frame.maxY < 0, "the window stayed offscreen")
        func nodes(_ visit: (NSObject) -> Bool) {
            for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
            func walk(_ node: NSObject, _ depth: Int) -> Bool {
                guard depth < 80 else { return true }
                if !visit(node) { return false }
                for child in node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] where !walk(child, depth + 1) { return false }
                return true
            }
            _ = walk(host, 0)
        }
        func text(_ node: NSObject, _ key: String) -> String { node.responds(to: NSSelectorFromString(key)) ? (node.value(forKey: key) as? String) ?? "" : "" }
        func frame(_ node: NSObject) -> NSRect { window.convertFromScreen((node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero) }
        func says(_ words: String) -> NSRect? {
            var found: NSRect?
            nodes { node in if [text(node, "accessibilityLabel"), text(node, "accessibilityValue")].contains(where: { $0.contains(words) }) { found = frame(node); return false }; return true }
            return found
        }
        /// The link's place: VoiceOver's order and edges, and the line from the picture (the nth run of
        /// rows in the link colour), as in MessageLinksReproTests.
        func link(_ title: String) -> NSPoint? {
            var found: (frame: NSRect, order: Int, area: NSRect)?
            nodes { node in
                guard found == nil, String(describing: type(of: node)).contains("TextInteractionView"), let view = node as? NSView else { return true }
                var links: [(String, NSRect)] = []
                @MainActor func gather(_ n: NSObject) { if text(n, "accessibilityRole") == "AXLink" { links.append((text(n, "accessibilityLabel"), frame(n))) }; for c in (n.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] { gather(c) } }
                gather(node); let whole = text(node, "accessibilityValue") as NSString
                links.sort { whole.range(of: $0.0).location < whole.range(of: $1.0).location }
                if let n = links.firstIndex(where: { $0.0 == title }) { found = (links[n].1, n, view.convert(view.bounds, to: nil)) }
                return true
            }
            guard let found, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = CGFloat(rep.pixelsHigh) / host.bounds.height; var bands: [(Int, Int)] = []
            for y in max(0, Int((host.bounds.height - found.area.maxY) * scale))...min(rep.pixelsHigh - 1, Int((host.bounds.height - found.area.minY) * scale)) {
                let lit = stride(from: Int(found.frame.minX * scale), to: Int(found.frame.maxX * scale), by: 1).contains { x in
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return c.redComponent > 0.8 && c.greenComponent > 0.45 && c.greenComponent < 0.8 && c.blueComponent < 0.4
                }
                if lit { if let last = bands.last, y - last.1 <= Int(6 * scale) { bands[bands.count - 1].1 = y } else { bands.append((y, y)) } }
            }
            guard bands.indices.contains(found.order) else { return nil }
            return NSPoint(x: found.frame.midX, y: host.bounds.height - CGFloat(bands[found.order].0 + bands[found.order].1) / 2 / scale)
        }
        var number = 100
        func click(_ place: NSPoint) {
            window.pointer = place; number += 1
            for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                  eventNumber: number, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) { NSApp.postEvent(event, atStart: false) }
                pump(0.06)
            }
            pump(0.9)
        }
        var shot = 0
        func picture(_ label: String) {
            guard let shots, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep); shot += 1
            try? fm.createDirectory(at: shots, withIntermediateDirectories: true)
            let file = String(format: "files-%02d-%@.png", shot, label)
            try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(file)); print("SHOT " + file)
        }
        /// A press on plain words first, as a reader would: it puts an open notice away.
        func settleNotice() { if says("Can’t open") != nil, let words = says("Earlier 5.") { click(NSPoint(x: words.midX, y: words.midY)) } }
        func follow(_ title: String) -> Bool { settleNotice(); guard let spot = link(title) else { return false }; click(spot); return true }
        func browser() -> AriadneBrowser? { AriadneBrowser.lastMade }

        // Refused first, while the drawer is closed.
        for (title, name, why) in [("the outside page", "private.html", outsideReason), ("the way out", "way-out.html", outsideReason), ("the missing page", "gone.html", "There's no file there any more.")] {
            let spot = link(title), clicked = follow(title), notice = says("Can’t open “\(name)”: \(why)")
            check(clicked && notice != nil && pages.isEmpty, "a click on “\(title)” is refused, and says why")
            check(spot != nil && notice.map { abs($0.midY - spot!.y) < 60 } ?? false, "…right beside the link (\(notice.map { Int(spot!.y - $0.midY) } ?? -1) points below it)")
            picture(title.replacingOccurrences(of: " ", with: "-"))
            if title != "the missing page", let x = says("Dismiss") { click(NSPoint(x: x.midX, y: x.midY)); check(says("Can’t open") == nil, "its Dismiss button puts it away") }
        }
        check(follow("the report") && pages.last?.loads.first?.path == "/pages/My report.html" && browser()?.shown == true, "a click on the report opens it in Ariadne (asked for \(pages.last?.loads.first?.path ?? "nothing"))")
        check(says("Can’t open") == nil, "…and the last refusal is gone")
        picture("the-report")
        check(follow("the script") && pages.last?.loads.first?.path == "/run.command", "a click on a script opens its text in Ariadne")
        check(browser()?.folder?.isLinkedFile == true, "Ariadne holds it by the file link's rules")

        // The folder is taken off the Project: the page closes and the link is refused.
        var changed = store.projects.first { $0.id == project.id }!
        changed.folders = [try grant(second)]
        check(store.updateProject(changed, reconnect: false), "the folder is taken off the Project")
        pump(0.8)
        check(browser()?.folder == nil, "its page closes")
        check(follow("the report") && says("Can’t open “My report.html”: " + outsideReason) != nil, "and the same link is refused now")
        check(FileLinksNoOpen.opened.isEmpty, "nothing was handed to the Mac in this whole run (\(FileLinksNoOpen.opened))")
        print("FileLinksTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
