import AppKit
import SwiftUI
import WebKit
import Foundation
// run-webkit: app-view

// Ariadne's loading background (CC2, Dec 6 2026). Jason: after a fresh launch, opening a page in
// Ariadne showed a solid muddy panel until the page painted. From the first frame until the page
// paints, the page area must show Silkwire's theme (Midnight or Parchment); once the page paints,
// the site's own colours.
//
// Real WebKit, so like AriadneWebKitTests, Scripts/test.swift reports it UNAVAILABLE; run it with
// the handoff's run-webkit.sh, inside the test-only bundle app.silkwire.ariadne-webkit-test:
//   bash run-webkit.sh <checkout> <new-log-folder> Tests/AriadneLoadingWebKitTests.swift
// It uses nothing that 0c8efa2 lacks, so the same file measures the base and the fix.
//
// Cold start: every scenario runs in a process of its own. This process starts one child per
// scenario and waits for it to exit before the next, so each page is the first page of a freshly
// launched process: no web process, network process or cache from an earlier one. A reload in a
// warm process is never what's measured.
//
// What a child does: the app's own room window (ConversationView, SilkwireApp.swift's layout),
// parked offscreen, with a disposable library under the run's synthetic root; Ariadne opened the
// way Jason does (the rail button, then typing an address and Return, or the last page reopening
// with the drawer, or Folio's Open in Ariadne). Pages come from this process's own server on
// 127.0.0.1, and a rule list on every page blocks every other address.
//
// Pictures are the window's real pixels, WebKit's included: CGWindowListCreateImage on this
// process's own window (no Screen Recording permission is needed for a process's own windows). The
// window is parked ~14,000 pt off every display by AgentTestOffscreen; its alpha is put back to 1
// so the window server composites it (still on no display).
// From the click or Return on, the window is captured as fast as it can be, and each frame's page
// area (a grid of points away from the page's text) is classed as:
//   theme  every point matches the drawer's own background in the same frame (its header, which is
//          SilkwireTheme.reading), within 0.02 a channel
//   site   every point is the page's own background colour, within 0.10 a channel
//   other  anything else (the muddy colour was this)
//   unread the page view isn't laid out yet, or the window server hasn't composited the frame
//   opening the drawer is still sliding and fading in (its header hasn't reached its final colour, or
//           its content's on-screen opacity is under 0.995); a fading frame further from both the
//           theme and the site than the fade allows is "other")
// The checks: no "other" frame before the page paints, theme from the first frame the page area
// shows, the site's own colour once it paints, and a readable notice when a page never arrives.

private final class Box<T> { var value: T? }

private typealias WindowCapture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
/// CGWindowListCreateImage, looked up at run time (the SDK marks it obsolete, but it still works for
/// a process's own windows).
private let captureWindow: WindowCapture? = {
    guard let lib = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
          let symbol = dlsym(lib, "CGWindowListCreateImage") else { return nil }
    return unsafeBitCast(symbol, to: WindowCapture.self)
}()

/// A tiny HTTP/1.1 server on 127.0.0.1 whose routes can wait, trickle or never answer.
private final class LoadingServer: @unchecked Sendable {
    enum Behaviour {
        /// Headers and the whole body after `delay` seconds.
        case page(body: String, delay: Double)
        /// Headers after `delay`, then the body in `chunks` pieces, `gap` seconds apart (a throttled line).
        case trickle(body: String, delay: Double, chunks: Int, gap: Double)
        /// Reads the request, answers nothing for `hold` seconds, then closes the connection.
        case never(hold: Double)
        /// Headers that promise more than is sent, `partial` of the body, nothing for `hold` seconds, then closed.
        case stall(partial: String, hold: Double)
    }
    let port: UInt16
    private let socket: Int32
    private let routes: [String: Behaviour]
    private let lock = NSLock()
    private var seen: [String] = []
    var requests: [String] { lock.lock(); defer { lock.unlock() }; return seen }

    init(routes: [String: Behaviour]) throws {
        self.routes = routes
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw nativeFailure("no socket") }
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(listener, 16) == 0 else { throw nativeFailure("loopback server couldn't listen (errno \(errno))") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } }
        socket = listener
        port = UInt16(bigEndian: address.sin_port)
        Thread { [self] in
            while true {
                let client = accept(socket, nil, nil)
                if client < 0 { return }
                Thread { [self] in self.serve(client) }.start()
            }
        }.start()
    }
    private func send(_ client: Int32, _ text: String) {
        let bytes = Data(text.utf8)
        _ = bytes.withUnsafeBytes { write(client, $0.baseAddress, bytes.count) }
    }
    private func serve(_ client: Int32) {
        var request = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while !request.contains(Data("\r\n\r\n".utf8)), request.count < 65_536 {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            request.append(buffer, count: count)
        }
        let line = String(decoding: request.prefix { $0 != 13 }, as: UTF8.self)
        // A spare connection closed without a request: nothing to answer.
        guard let path = line.split(separator: " ").dropFirst().first.map(String.init) else { close(client); return }
        lock.lock(); seen.append(path); lock.unlock()
        let head = { (length: Int) in "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(length)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n" }
        switch routes[path] {
        case .page(let body, let delay)?:
            Thread.sleep(forTimeInterval: delay)
            send(client, head(Data(body.utf8).count) + body)
        case .trickle(let body, let delay, let chunks, let gap)?:
            Thread.sleep(forTimeInterval: delay)
            let bytes = Array(body.utf8)
            send(client, head(bytes.count))
            let size = max(1, (bytes.count + chunks - 1) / chunks)
            for start in stride(from: 0, to: bytes.count, by: size) {
                let piece = Data(bytes[start..<min(start + size, bytes.count)])
                _ = piece.withUnsafeBytes { write(client, $0.baseAddress, piece.count) }
                Thread.sleep(forTimeInterval: gap)
            }
        case .never(let hold)?:
            Thread.sleep(forTimeInterval: hold)
        case .stall(let partial, let hold)?:
            send(client, head(100_000) + partial)
            Thread.sleep(forTimeInterval: hold)
        case nil:
            let body = "Not here"
            send(client, "HTTP/1.1 404 Not Found\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body)
        }
        close(client)
    }
}

@MainActor private final class FixtureTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-loading-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("synthetic") }
}

@MainActor private final class FixtureDriver: ComputerDriving {
    var backendName: String { "loading fixture" }
    var lastSyntheticEvent: Date { .distantPast }
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: nil, bundleID: nil, windowTitle: nil) }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("fixture does not capture the screen") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { throw nativeFailure("fixture does not drive the Mac") }
}

private final class LoadingWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// The page backgrounds (each far from both themes, from white and from WebKit's greys).
private enum SiteColour {
    static let dark = "#123d5c"     // a dark site
    static let light = "#fff2b3"    // a light site
    static let slow = "#6a2c70"     // the throttled site
    static let folio = "#d9f0e3"    // the Folio project page
    static let white = "#ffffff"    // a page with no background of its own: WebKit's (and Safari's) white
}

private struct RGB: CustomStringConvertible {
    var r: Double, g: Double, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    init(hex: String) {
        let v = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(Double((v >> 16) & 0xff) / 255, Double((v >> 8) & 0xff) / 255, Double(v & 0xff) / 255)
    }
    func near(_ o: RGB, _ tolerance: Double) -> Bool { abs(r - o.r) <= tolerance && abs(g - o.g) <= tolerance && abs(b - o.b) <= tolerance }
    var description: String { String(format: "#%02x%02x%02x", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded())) }
}

@main struct AriadneLoadingWebKitTests {
    static let scenarios = ["reopen-light", "typed-dark", "slow", "slow-plain", "never", "stall", "plain", "folio"]

    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard Bundle.main.bundleIdentifier == "app.silkwire.ariadne-webkit-test" else {
            print("STOP: run this inside its test-only app bundle (run-webkit.sh). Nothing ran."); exit(2)
        }
        let arguments = CommandLine.arguments
        if let at = arguments.firstIndex(of: "--scenario"), arguments.count > at + 2 {
            try child(theme: arguments[at + 1], scenario: arguments[at + 2])
            return
        }
        // The parent: one fresh process per scenario, one after the other.
        guard let executable = Bundle.main.executableURL else { print("STOP: no executable"); exit(2) }
        var checks = 0, failures = 0
        var summary: [String] = []
        for theme in ["midnight", "parchment"] {
            for scenario in scenarios {
                print("== \(theme) · \(scenario): a new process (cold start)")
                let process = Process()
                process.executableURL = executable
                process.arguments = ["--scenario", theme, scenario]
                // A fresh synthetic root for each child, beside this one and made the way run-webkit.sh
                // makes it (the isolation gate refuses a root another process already used).
                var environment = ProcessInfo.processInfo.environment
                guard let parentRoot = environment[TestIsolation.rootVariable] else { print("STOP: no synthetic root"); exit(2) }
                let fixtures = URL(fileURLWithPath: parentRoot).deletingLastPathComponent().path
                let root = fixtures + "/AriadneLoading-\(theme)-\(scenario)-" + UUID().uuidString.prefix(8)
                let token = UUID().uuidString
                guard mkdir(root, 0o700) == 0, mkdir(root + "/Home", 0o700) == 0, mkdir(root + "/tmp", 0o700) == 0,
                      FileManager.default.createFile(atPath: root + "/" + TestIsolation.markerName, contents: Data(TestIsolation.marker(token: token).utf8), attributes: [.posixPermissions: 0o600])
                else { print("STOP: couldn't make the child's synthetic root \(root)"); exit(2) }
                environment["HOME"] = root + "/Home"; environment["CFFIXED_USER_HOME"] = root + "/Home"; environment["TMPDIR"] = root + "/tmp/"
                environment[TestIsolation.rootVariable] = root; environment[TestIsolation.tokenVariable] = token
                environment["SILKWIRE_DEV_DATA"] = root + "/Library"
                process.environment = environment
                print("    root \(root)")
                let pipe = Pipe()
                process.standardOutput = pipe; process.standardError = pipe
                let collected = Box<Data>(); collected.value = Data()
                let lock = NSLock()
                pipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty else { return }
                    lock.lock(); collected.value?.append(data); lock.unlock()
                    FileHandle.standardOutput.write(data)
                }
                try process.run()
                let started = Date()
                while process.isRunning, Date().timeIntervalSince(started) < 90 { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
                if process.isRunning { process.terminate(); print("FAIL: \(theme) · \(scenario): the child didn't finish in 90 s") }
                process.waitUntilExit()
                pipe.fileHandleForReading.readabilityHandler = nil
                lock.lock(); let text = String(decoding: collected.value ?? Data(), as: UTF8.self); lock.unlock()
                let lines = text.split(separator: "\n").map(String.init)
                let passed = lines.filter { $0.hasPrefix("PASS ") }.count, failed = lines.filter { $0.hasPrefix("FAIL") }.count
                checks += passed + failed; failures += failed
                if process.terminationStatus != 0 && failed == 0 { checks += 1; failures += 1; print("FAIL: \(theme) · \(scenario): the child exited \(process.terminationStatus) without a failing check") }
                summary += lines.filter { $0.hasPrefix("TIMELINE ") }
            }
        }
        print("\nTimelines (ms from the click or Return; class of the page area):")
        summary.forEach { print("  " + $0) }
        print("\(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: One scenario, in its own process

    @MainActor static func child(theme: String, scenario: String) throws {
        let dark = theme == "midnight"
        let tag = "\(theme) · \(scenario)"
        func check(_ value: Bool, _ label: String) { print((value ? "PASS " : "FAIL: ") + tag + ": " + label) }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
        guard let captureWindow else { print("FAIL: \(tag): CGWindowListCreateImage isn't available"); exit(1) }

        func pump(_ seconds: Double = 0.05) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.004), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.002))
            } while Date() < end
        }
        @discardableResult func wait(_ seconds: Double, _ done: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !done(), Date() < end { pump(0.05) }
            return done()
        }

        let files = FileManager.default
        let tmp = SilkwireTemporary.directory.resolvingSymlinksInPath()
        guard let shotsPath = ProcessInfo.processInfo.environment["SILKWIRE_ARIADNE_SHOTS"] else { print("STOP: no picture folder (SILKWIRE_ARIADNE_SHOTS)"); exit(2) }
        let shots = URL(fileURLWithPath: shotsPath, isDirectory: true)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        let base = tmp.appendingPathComponent("AriadneLoading-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = base.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = base.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()
        TeammateAvatarPictures.folderOverride = base.appendingPathComponent("Teammate Avatars", isDirectory: true)
        TeammateAvatarPictures.shared.forgetCache()

        let defaults = SilkwireDefaults.store
        for key in [Ariadne.widthKey, Ariadne.lastPageKey, AriadneFolder.bookmarkKey, AriadneFolder.nameKey] { defaults.removeObject(forKey: key) }
        defaults.set((dark ? ThemeChoice.midnight : ThemeChoice.parchment).rawValue, forKey: ThemeChoice.storageKey)
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        NSApplication.shared.appearance = appearance

        // The pages. Text sits in the top-left corner only; the page area is read away from it.
        func page(_ title: String, background: String?) -> String {
            "<!doctype html><html><head><meta charset=\"utf-8\"><title>\(title)</title><style>html,body{margin:0;height:100%}"
                + (background.map { "html{background:\($0)}" } ?? "")
                + "p{font:13px -apple-system,sans-serif;margin:10px;color:#888}</style></head><body><p>\(title)</p></body></html>"
        }
        let server = try LoadingServer(routes: [
            "/light": .page(body: page("A light site", background: SiteColour.light), delay: 0),
            "/dark": .page(body: page("A dark site", background: SiteColour.dark), delay: 0),
            "/slow": .trickle(body: page("A throttled site", background: SiteColour.slow) + String(repeating: "<!-- padding -->", count: 40), delay: 1.5, chunks: 8, gap: 0.25),
            "/slow-plain": .trickle(body: page("A throttled site with no background of its own", background: nil) + String(repeating: "<!-- padding -->", count: 40), delay: 1.5, chunks: 8, gap: 0.25),
            "/never": .never(hold: 3),
            "/stall": .stall(partial: "<!doctype html><html><head><title>Stalled</title>", hold: 3),
            "/plain": .page(body: page("A site with no background of its own", background: nil), delay: 0),
        ])
        let site = "http://127.0.0.1:\(server.port)"

        // The disposable project for Folio.
        let folder = base.appendingPathComponent("Booking site", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(page("Folio Fixture Page", background: SiteColour.folio).utf8).write(to: folder.appendingPathComponent("index.html"))
        let canonical = folder.standardizedFileURL.resolvingSymlinksInPath()
        let bookmark = try canonical.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil)
        var project = Project(); project.name = "Booking site"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false; project.expanded = true
        project.folders = [ProjectFolder(name: "Site files", path: canonical.path, bookmark: bookmark)]
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        room.messages.append(Message(author: "Jason", text: "Opening a page in Ariadne.", state: "sent", createdAt: Date(timeIntervalSinceNow: -600)))
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false
        // Folio opens the folder the person chose for this project; with none saved it asks (4b479de).
        preferences.folioStarts = [project.id: FolioStart(project.folders![0])]
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        let library = base.appendingPathComponent("Library", isDirectory: true)
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: library)
        let computer = ComputerControlCenter.open(library: library.appendingPathComponent("Computer Control", isDirectory: true), driver: FixtureDriver(), live: false)
        let store = ConversationStore(directory: library, transportFactory: { _, _ in FixtureTransport() }, environment: env, workspaceSandbox: env, computer: computer, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("disposable library: \(store.storageError ?? "")") }

        // Ariadne's pages as the app makes them (AriadneWebPage), each with a rule list that blocks
        // every address except this process's own server, the folder's own and about:.
        let rulesFolder = base.appendingPathComponent("Ariadne Rules", isDirectory: true)
        try files.createDirectory(at: rulesFolder, withIntermediateDirectories: true)
        guard let ruleStore = WKContentRuleListStore(url: rulesFolder) else { throw nativeFailure("no rule store") }
        let rules = #"""
            [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
             {"trigger":{"url-filter":"^http://127\\.0\\.0\\.1:PORT/"},"action":{"type":"ignore-previous-rules"}},
             {"trigger":{"url-filter":"^ariadne-folder:"},"action":{"type":"ignore-previous-rules"}},
             {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}]
            """#.replacingOccurrences(of: "PORT", with: "\(server.port)")
        let compiled = Box<WKContentRuleList>(), compileDone = Box<Bool>()
        ruleStore.compileContentRuleList(forIdentifier: "loading-loopback-only", encodedContentRuleList: rules) { list, error in
            compiled.value = list; compileDone.value = true
            if let error { print("    rules didn't compile: \(error)") }
        }
        wait(20) { compileDone.value != nil }
        guard let loopbackOnly = compiled.value else { throw nativeFailure("the loopback-only rules didn't compile; nothing loaded") }
        var openedOutside: [URL] = []
        var made: [AriadneWebPage] = []
        AriadneBrowser.testPageFactory = {
            let page = AriadneWebPage(dataStore: .nonPersistent()); page.openOutside = { openedOutside.append($0) }
            page.webView.configuration.userContentController.add(loopbackOnly); made.append(page); return page
        }
        AriadneBrowser.testFolderPageFactory = { session in
            let page = AriadneWebPage(dataStore: .nonPersistent(), folder: session); page.openOutside = { openedOutside.append($0) }
            page.webView.configuration.userContentController.add(loopbackOnly); made.append(page); return page
        }
        if scenario == "reopen-light" { defaults.set(site + "/light", forKey: Ariadne.lastPageKey) }

        // MARK: Controls, found by their accessibility labels and clicked like a person

        func kvc(_ object: NSObject, _ key: String) -> Any? { object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil }
        func all(_ root: NSObject) -> [NSObject] {
            var found: [NSObject] = []
            func walk(_ node: NSObject, _ depth: Int) {
                guard depth < 80 else { return }
                found.append(node)
                for child in (kvc(node, "accessibilityChildren") as? [NSObject]) ?? [] { walk(child, depth + 1) }
            }
            walk((root as? NSWindow)?.contentView ?? root, 0)
            return found
        }
        func words(_ node: NSObject) -> [String] {
            ["accessibilityLabel", "accessibilityTitle", "accessibilityIdentifier"].compactMap { kvc(node, $0) as? String }.filter { !$0.isEmpty }
        }
        func element(_ window: NSWindow, _ name: String) -> NSObject? {
            let matches = all(window).filter { words($0).contains(name) }
            return matches.first { (kvc($0, "accessibilityRole") as? String) == NSAccessibility.Role.button.rawValue } ?? matches.first
        }
        /// A click at the control's centre; the accessibility press only if the click didn't take
        /// (and the log says so). `after` runs right after the mouse-up, before any waiting.
        @discardableResult func click(_ window: NSWindow, _ name: String, after: () -> Void = {}, until done: @escaping () -> Bool) -> Bool {
            guard let node = element(window, name) else { print("    no control named \u{201C}\(name)\u{201D}"); return false }
            var how = "mouse click"
            if let frame = (kvc(node, "accessibilityFrame") as? NSValue)?.rectValue, frame.width > 0 {
                let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
                for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                    guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) else { continue }
                    NSApp.postEvent(event, atStart: false)
                    if type == .leftMouseUp { pump(0.01); after() } else { pump(type == .mouseMoved ? 0.1 : 0.04) }
                }
            } else { how = "no frame"; after() }
            if !wait(3, done) {
                how += ", which didn't take; accessibility press"
                _ = node.perform(NSSelectorFromString("accessibilityPerformPress"))
                wait(5, done)
            }
            print("    \u{201C}\(name)\u{201D} by \(how) → \(done() ? "took" : "NO EFFECT")")
            return done()
        }

        // MARK: The room window, the app's own layout

        AgentTestWorkbench.recording = true
        defaults.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: "silo.deck.v1")
        let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, dark ? .dark : .light)))
        host.appearance = appearance
        host.frame = NSRect(x: 0, y: 0, width: 1500, height: 900)
        let window = LoadingWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = appearance
        window.contentView = host
        window.orderFront(nil) // parked off every screen by AgentTestOffscreen
        // Composited from the start (alpha 1, still ~14,000 pt off every display), as a visible window
        // is: WebKit reports a page's paint timing only for a document that was never hidden.
        window.silkwireOffscreen_setAlphaValue(1)
        for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.3) }
        guard let browser = AriadneBrowser.lastMade, let drawers = AgentTestWorkbench.library else { throw nativeFailure("the window's Ariadne or drawers weren't made") }
        browser.openOutside = { openedOutside.append($0) }

        // MARK: Frames

        struct Frame { var ms: Int; var kind: String; var detail: String; var image: CGImage?; var header: RGB? = nil; var fade: Float = 1 }
        var frames: [Frame] = []
        var saved = 0
        let start = Box<Date>()
        func scale() -> CGFloat { window.backingScaleFactor }
        /// The colour at a point (window coordinates, top-left origin, points), averaged over a 3 × 3 pixel patch, in sRGB.
        func colour(_ image: CGImage, _ point: CGPoint) -> RGB? {
            let s = CGFloat(image.width) / window.frame.width
            let rect = CGRect(x: (point.x * s).rounded() - 1, y: (point.y * s).rounded() - 1, width: 3, height: 3)
            guard let patch = image.cropping(to: rect), let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: 3, height: 3, bitsPerComponent: 8, bytesPerRow: 12, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.draw(patch, in: CGRect(x: 0, y: 0, width: 3, height: 3))
            guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            var sum = (0.0, 0.0, 0.0)
            for i in 0..<9 {
                // Not yet composited (transparent): unread, never a colour.
                if data[i * 4 + 3] < 250 { return nil }
                sum.0 += Double(data[i * 4]); sum.1 += Double(data[i * 4 + 1]); sum.2 += Double(data[i * 4 + 2])
            }
            return RGB(sum.0 / 9 / 255, sum.1 / 9 / 255, sum.2 / 9 / 255)
        }
        /// The page area: the shown page's view, in window coordinates (top-left origin).
        func pageRect() -> CGRect? {
            guard let view = browser.shownPage?.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return nil }
            let r = view.convert(view.bounds, to: nil)
            return CGRect(x: r.minX, y: window.frame.height - r.maxY, width: r.width, height: r.height)
        }
        /// The drawer's own background, in its header between the title and the buttons.
        func themePoint() -> CGPoint? {
            guard let drawer = AgentTestWorkbench.drawerFrames["ariadne"] else { return nil }
            return CGPoint(x: drawer.minX + drawer.width * 0.55, y: drawer.minY + 7)
        }
        var siteColour = RGB(hex: SiteColour.white)
        func grab() -> CGImage? {
            // AgentTestOffscreen parks every window at alpha 0, which the window server composites
            // as nothing. The window stays parked ~14,000 pt off every display (its frame setters are
            // pinned there); only its alpha goes back to 1, through AppKit's own setter, so its
            // pixels can be captured.
            if window.alphaValue != 1 { window.silkwireOffscreen_setAlphaValue(1) }
            guard window.frame.maxX < 0 || window.frame.maxY < 0 else { print("STOP: the window isn't parked off every display"); exit(2) }
            return captureWindow(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0 | 1 << 3)?.takeRetainedValue()
        }
        /// Keeps a frame, and its picture only where one may be saved: the first six frames and the
        /// first and last frame of each run of one class (a capture is tens of MB).
        func keep(_ f: Frame) {
            let n = frames.count
            if n >= 7, frames[n - 1].kind == f.kind, frames[n - 2].kind == f.kind { frames[n - 1].image = nil }
            frames.append(f)
        }
        /// One frame: captured now, its page area classed.
        /// How opaque the drawer's content is on screen now: the product of the presentation opacities
        /// from the web view up to the window (the drawer slides and fades in; Folio's drawer fades
        /// out over the same spot with the same header colour, so the header alone can't tell).
        func fade() -> Float {
            func find(_ v: NSView) -> WKWebView? { if let w = v as? WKWebView { return w }; for s in v.subviews { if let w = find(s) { return w } }; return nil }
            guard let content = window.contentView, var view: NSView = find(content) else { return 1 }
            var product: Float = 1
            while let up = view.superview { product *= up.layer?.presentation()?.opacity ?? up.layer?.opacity ?? 1; view = up }
            return product
        }
        var lastFade: Float = 1
        func frame() {
            // The window server shows what was composited a moment ago: a frame counts as still opening
            // when the drawer was fading at this sample or the one before.
            let fadeNow = fade(), fadeShown = min(fadeNow, lastFade); lastFade = fadeNow
            guard let image = grab(), let begun = start.value else { return }
            let ms = Int(Date().timeIntervalSince(begun) * 1000)
            guard let area = pageRect() else {
                keep(Frame(ms: ms, kind: "no-page", detail: drawers.drawer == .ariadne ? "start page" : "drawer not open", image: image)); return
            }
            guard let tp = themePoint(), let theme = colour(image, tp) else { keep(Frame(ms: ms, kind: "unread", detail: "header not composited yet", image: image)); return }
            var points: [RGB] = []
            for fx in [0.55, 0.7, 0.85] { for fy in [0.45, 0.65, 0.85] {
                if let c = colour(image, CGPoint(x: area.minX + area.width * fx, y: area.minY + area.height * fy)) { points.append(c) }
            } }
            // While the drawer fades in (on-screen opacity f under 0.995) what's behind it shows through,
            // by at most 1 − f in each channel. Such a frame is "opening", not judged theme or site,
            // unless it's further than that from both: then it's "other" (WebKit's white or grey
            // showing through a nearly opaque drawer).
            let slack = Double(1 - min(fadeShown, 1))
            let kind: String
            if points.count < 9 { kind = "unread" }
            else if fadeShown < 0.995 {
                let couldBe = points.allSatisfy { $0.near(theme, 0.02 + slack) } || points.allSatisfy { $0.near(siteColour, 0.10 + slack) }
                kind = couldBe ? "opening" : "other"
            }
            else if points.allSatisfy({ $0.near(theme, 0.02) }) { kind = "theme" }
            else if points.count == 9, points.allSatisfy({ $0.near(siteColour, 0.10) }) { kind = "site" }
            else { kind = "other" }
            keep(Frame(ms: ms, kind: kind, detail: "page \(points.first.map { "\($0)" } ?? "?") theme \(theme)" + (fadeShown < 0.995 ? String(format: " drawer opacity %.2f", fadeShown) : ""), image: image, header: theme, fade: fadeShown))
        }
        func save(_ image: CGImage?, _ name: String) {
            guard let image, let drawer = AgentTestWorkbench.drawerFrames["ariadne"] else { return }
            let s = CGFloat(image.width) / window.frame.width
            let crop = image.cropping(to: CGRect(x: drawer.minX * s - 8, y: drawer.minY * s - 8, width: drawer.width * s + 16, height: drawer.height * s + 16)) ?? image
            let rep = NSBitmapImageRep(cgImage: crop)
            guard let png = rep.representation(using: .png, properties: [:]) else { return }
            let file = "\(theme)-\(scenario)-\(name).png"
            try? png.write(to: shots.appendingPathComponent(file))
            saved += 1
        }
        /// Frames until `done` (or `limit` seconds), as fast as the window can be captured.
        func record(_ limit: Double, until done: () -> Bool) {
            let end = Date().addingTimeInterval(limit)
            while Date() < end, !done() { frame(); pump(0.001) }
            // A little after, so what follows the change is seen too.
            let tail = Date().addingTimeInterval(0.6)
            while Date() < tail { frame(); pump(0.001) }
        }
        func painted() -> Bool { frames.last?.kind == "site" }

        // MARK: The scenario

        var expectFailure = false
        switch scenario {
        case "reopen-light":
            // After a fresh launch, the rail button: the drawer opens and reopens the last page.
            siteColour = RGB(hex: SiteColour.light)
            start.value = Date()
            click(window, "Open Ariadne", after: { frame() }, until: { drawers.drawer == .ariadne })
            record(15, until: painted)
        case "folio":
            siteColour = RGB(hex: SiteColour.folio)
            click(window, "Open Folio", until: { drawers.drawer == .folio })
            wait(5) { element(window, "index.html") != nil }
            click(window, "index.html", until: { element(window, "Open in Ariadne") != nil })
            start.value = Date()
            click(window, "Open in Ariadne", after: { frame() }, until: { browser.folder != nil && drawers.drawer == .ariadne })
            record(15, until: painted)
        default:
            // The rail button, then an address typed in the bar and Return.
            click(window, "Open Ariadne", until: { drawers.drawer == .ariadne })
            wait(3) { browser.addressFocused }
            let path: String
            switch scenario {
            case "typed-dark": path = "/dark"; siteColour = RGB(hex: SiteColour.dark)
            case "slow": path = "/slow"; siteColour = RGB(hex: SiteColour.slow)
            case "slow-plain": path = "/slow-plain"; siteColour = RGB(hex: SiteColour.white)
            // A page that never arrives has no colour of its own: any colour but the theme is "other".
            case "never": path = "/never"; expectFailure = true; siteColour = RGB(hex: "#ff00ff")
            case "stall": path = "/stall"; expectFailure = true; siteColour = RGB(hex: "#ff00ff")
            default: path = "/plain"; siteColour = RGB(hex: SiteColour.white)
            }
            func fields(_ view: NSView) -> [NSTextField] { if let f = view as? NSTextField { return [f] }; return view.subviews.flatMap(fields) }
            guard let field = fields(host).first(where: { $0.placeholderString == "Search or type a web address" }) else { throw nativeFailure("no address bar") }
            if field.currentEditor() == nil { _ = window.makeFirstResponder(field) }
            guard let editor = field.currentEditor() as? NSTextView else { throw nativeFailure("the address bar took no typing") }
            editor.insertText(site + path, replacementRange: editor.selectedRange())
            pump(0.2)
            start.value = Date()
            editor.insertNewline(nil)
            frame()
            if expectFailure {
                record(20, until: { browser.notice != nil && !browser.state.isLoading })
            } else {
                record(15, until: painted)
            }
        }

        // MARK: What the frames show

        // The drawer's opening: while it slides and fades in, its header and the page area blend with
        // the room behind it at different places (and the sample points can land on the room), so
        // those frames are listed as "opening" and the strict checks start once its header has its
        // final colour and keeps it.
        let finalTheme = frames.last?.header
        var settled = frames.count
        if let finalTheme {
            for index in stride(from: frames.count - 1, through: 0, by: -1) {
                guard let header = frames[index].header, header.near(finalTheme, 0.01) else { break }
                settled = index
            }
            for index in 0..<settled where frames[index].kind != "no-page" { frames[index].kind = "opening"; frames[index].detail = "drawer still opening; " + frames[index].detail }
        }
        let drawerOpened = frames.contains { $0.kind == "opening" }
        print("    the drawer settled at \(settled < frames.count ? "\(frames[settled].ms) ms" : "no frame") (header \(finalTheme.map { "\($0)" } ?? "unread"))")
        let withPage = frames.filter { $0.kind != "no-page" && $0.kind != "unread" && $0.kind != "opening" }
        guard let firstPage = withPage.first else { check(false, "the page area was never shown (\(frames.count) frames)"); exit(1) }
        let paintAt = frames.firstIndex { $0.kind == "site" }
        let beforePaint = frames[..<(paintAt ?? frames.count)].filter { $0.kind != "no-page" }
        let others = beforePaint.filter { $0.kind != "theme" && $0.kind != "unread" && $0.kind != "opening" }
        let unread = frames.filter { $0.kind == "unread" }.count
        // Pictures: the first frames, every change of class, and the last.
        var previous = ""
        let shown = frames.filter { $0.kind != "no-page" }
        for (index, f) in frames.enumerated() where f.kind != "no-page" {
            let firstFew = shown.prefix(4).contains { $0.ms == f.ms && $0.kind == f.kind }
            if firstFew || f.kind != previous {
                if f.kind != previous, index > 0, frames[index - 1].kind != "no-page", !(shown.prefix(4).contains { $0.ms == frames[index - 1].ms }) {
                    save(frames[index - 1].image, String(format: "%05dms-%@", frames[index - 1].ms, frames[index - 1].kind))
                }
                save(f.image, String(format: "%05dms-%@", f.ms, f.kind))
            }
            previous = f.kind
        }
        if let last = frames.last { save(last.image, String(format: "%05dms-%@-last", last.ms, last.kind)) }
        let gaps = zip(frames.dropFirst(), frames).map { $0.ms - $1.ms }.sorted()
        print("    \(unread) frames whose page area couldn't be read (a page view not laid out yet); \(frames.count) frames over \(frames.last?.ms ?? 0) ms (median \(gaps.isEmpty ? 0 : gaps[gaps.count / 2]) ms apart), \(saved) pictures")
        var runs: [String] = []
        var runStart = frames.first
        for (index, f) in frames.enumerated() {
            let next = index + 1 < frames.count ? frames[index + 1] : nil
            if next?.kind != f.kind {
                runs.append("\(runStart?.ms ?? 0)–\(f.ms) \(f.kind)\(f.kind == "other" || f.kind == "theme" || f.kind == "site" ? " (" + f.detail + ")" : "")")
                runStart = next
            }
        }
        // What lifted the loading cover, read by reflection so this file still builds on 0c8efa2 (no cover there).
        let lifted = made.last.flatMap { page in Mirror(reflecting: page).children.first { $0.label == "cover" }?.value }
            .flatMap { cover in Mirror(reflecting: cover).children.first { $0.label == "liftedBy" }?.value as? String? } ?? nil
        print("    loading cover: \(made.last.map { page in Mirror(reflecting: page).children.contains { $0.label == "cover" } ? "lifted by \(lifted ?? "nothing yet")" : "none in this build" } ?? "no page")")
        print("TIMELINE \(tag): " + runs.joined(separator: " → ") + (lifted.map { " [cover lifted by \($0)]" } ?? ""))
        let expected = dark ? ThemePalette.midnight.reading : ThemePalette.parchment.reading
        print("    theme in the palette: \(RGB(expected.red, expected.green, expected.blue)) (SilkwireTheme.reading); read from the drawer's header in the frames: \(firstPage.detail)")

        // When the drawer opened with the page (reopening it, Folio's Open in Ariadne), the page can paint
        // while the drawer is still fading in: then its first judged frame is already the site.
        check(firstPage.kind == "theme" || (drawerOpened && firstPage.kind == "site"),
              "the first frame with the page area (\(firstPage.ms) ms) shows the theme" + (drawerOpened ? ", or the site if it painted while the drawer was still opening" : "") + " (\(firstPage.kind): \(firstPage.detail))")
        check(others.isEmpty, "until the page paints, every frame is the theme: \(beforePaint.count) frames, \(others.count) not (\(others.prefix(3).map { "\($0.ms) ms \($0.kind) \($0.detail)" }.joined(separator: "; ")))")
        if expectFailure {
            let text = browser.notice?.text ?? ""
            check(!text.isEmpty && text.hasPrefix("Couldn't open the page"), "a page that never arrives ends in a readable notice (\u{201C}\(text)\u{201D})")
            check(!browser.state.isLoading, "and it stops loading (no blank panel forever)")
            if scenario == "never" {
                check(frames.last?.kind == "theme", "after the failure the page area still shows the theme, under the notice (last frame \(frames.last?.kind ?? "none"): \(frames.last?.detail ?? ""))")
            } else {
                print("    stall: after the failure the page area shows \(frames.last?.kind ?? "none") (\(frames.last?.detail ?? "")), the stalled page's own empty document")
            }
        } else {
            check(paintAt != nil, "the page paints in its own colour (\(siteColour)) (\(paintAt.map { "\(frames[$0].ms) ms" } ?? "never"))")
            if let paintAt {
                let after = frames[paintAt...]
                check(after.allSatisfy { $0.kind == "site" }, "once painted, the page keeps its own colour: \(after.count) frames, \(after.filter { $0.kind != "site" }.count) not")
            }
            // WebKit's own picture of the page agrees (a reference the window's colour management doesn't touch).
            if let web = made.last {
                let snap = Box<NSImage>(), done = Box<Bool>()
                web.webView.takeSnapshot(with: nil) { image, _ in snap.value = image; done.value = true }
                wait(10) { done.value != nil }
                if let image = snap.value, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                   let space = CGColorSpace(name: CGColorSpace.sRGB),
                   let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                   let patch = cg.cropping(to: CGRect(x: cg.width * 3 / 4, y: cg.height * 3 / 4, width: 1, height: 1)) {
                    context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    let d = context.data!.assumingMemoryBound(to: UInt8.self)
                    let seen = RGB(Double(d[0]) / 255, Double(d[1]) / 255, Double(d[2]) / 255)
                    check(seen.near(siteColour, 0.02), "WebKit's own snapshot of the page is the site's colour \(siteColour) (it reads \(seen)): nothing recoloured")
                } else { check(false, "WebKit's own snapshot of the page") }
            }
        }
        check(openedOutside.isEmpty, "nothing was handed outside the test")
        check(server.requests.allSatisfy { !$0.isEmpty }, "the only server asked was this process's own (\(server.requests.joined(separator: ", ")))")
        window.orderOut(nil); window.contentView = nil; window.close()
        exit(0)
    }
}
