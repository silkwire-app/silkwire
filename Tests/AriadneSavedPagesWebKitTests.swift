import AppKit
import SwiftUI
import WebKit
import Foundation
// run-webkit: app-view

// Ariadne saved pages (Dec 9), with the real WebKit page in the real room window, across a quit and
// reopen. Like the other Ariadne WebKit suites, Scripts/test.swift reports it UNAVAILABLE; the
// handoff's run-webkit.sh runs it in the test-only bundle app.silkwire.ariadne-webkit-test with a
// synthetic home:
//   bash run-webkit.sh <checkout> <new-log-folder> Tests/AriadneSavedPagesWebKitTests.swift
//
// The one website is a server this test runs on 127.0.0.1 with a disposable page named
// "Bookmark test". Ariadne's settings live in a preferences file inside this run's synthetic
// folder, read and written by macOS's own preferences system (the kind the app uses), never Jason's.
// 1. "save" process: the room window opens Ariadne, the page loads, ⌘D (a key event) saves it, the
//    bar shows it. Then another page, and the app quits (NSApplication terminate).
// 2. "reopen" process: a new window reopens on the last page; the bar still has "Bookmark test";
//    one mouse click on it opens it.
// 3. This process checks the server saw each load, and the preferences file on disk.

private final class Box<T> { var value: T? }

@MainActor private final class FixtureTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-ariadne-saved-" + UUID().uuidString); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("synthetic") }
}

private final class SavedWebKitWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// A tiny HTTP/1.1 server on 127.0.0.1 (a free port), answering GETs from a fixed table.
private final class LoopbackServer: @unchecked Sendable {
    let port: UInt16
    private let socket: Int32
    private let routes: [String: Data]
    private let lock = NSLock()
    private var seen: [String] = []
    var requests: [String] { lock.lock(); defer { lock.unlock() }; return seen }

    init(routes: [String: Data]) throws {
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
        Thread { [self] in self.acceptLoop() }.start()
    }
    private func acceptLoop() {
        while true {
            let client = accept(socket, nil, nil)
            if client < 0 { return }
            Thread { [self] in self.serve(client) }.start()
        }
    }
    private func serve(_ client: Int32) {
        var request = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while !request.contains(Data("\r\n\r\n".utf8)), request.count < 65_536 {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            request.append(buffer, count: count)
        }
        let line = String(decoding: request.prefix { $0 != 13 }, as: UTF8.self)
        guard let path = line.split(separator: " ").dropFirst().first.map(String.init) else { close(client); return }
        lock.lock(); seen.append(path); lock.unlock()
        let body = routes[path]
        let payload = body ?? Data("Not here".utf8)
        let head = "HTTP/1.1 \(body == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(payload.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        let bytes = Data(head.utf8) + payload
        _ = bytes.withUnsafeBytes { write(client, $0.baseAddress, bytes.count) }
        close(client)
    }
}

@main struct AriadneSavedPagesWebKitTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard Bundle.main.bundleIdentifier == "app.silkwire.ariadne-webkit-test" else {
            print("STOP: run this suite inside its test-only app bundle (run-webkit.sh); bundle is \(Bundle.main.bundleIdentifier ?? "none"). Nothing ran.")
            exit(2)
        }
        let environment = ProcessInfo.processInfo.environment
        let phase = environment["ARIADNE_SAVED_PHASE"] ?? "main"
        let tmp = SilkwireTemporary.directory.resolvingSymlinksInPath()
        let shots = environment["SILKWIRE_ARIADNE_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true) }

        if phase == "main" {
            // MARK: 3. The parent: the website, the two processes, and what they left behind
            func html(_ title: String, _ body: String) -> Data {
                Data("<!doctype html><html><head><meta charset=\"utf-8\"><title>\(title)</title><style>body{font:16px -apple-system,sans-serif;margin:36px;color:#1d1d1f;background:#fbfbfd}h1{font-size:28px}</style></head><body>\(body)</body></html>".utf8)
            }
            let server = try LoopbackServer(routes: [
                "/bookmark-test": html("Bookmark test", "<h1>Bookmark test</h1><p>A disposable local page, served from 127.0.0.1 by the test.</p>"),
                "/elsewhere": html("Somewhere else", "<h1>Somewhere else</h1><p>Another local page, so the saved one has to be opened from the bar.</p>"),
            ])
            let site = "127.0.0.1:\(server.port)"
            let prefs = tmp.appendingPathComponent("ariadne-saved-prefs-" + UUID().uuidString.prefix(8))
            let library = tmp.appendingPathComponent("ariadne-saved-library-" + UUID().uuidString.prefix(8), isDirectory: true)
            print("    loopback site: http://\(site)/  preferences: \(prefs.path).plist")
            for step in ["save", "reopen"] {
                // Each process proves its own storage root at its first line by making the root's probe file.
                if let token = environment["SILKWIRE_ISOLATED_TOKEN"] {
                    try? FileManager.default.removeItem(at: tmp.appendingPathComponent("isolation-probe-" + token))
                }
                // The window makes the run's (empty) data folder; the next process needs a fresh root
                // again. rmdir only removes it while it's empty: anything in it stops the next process.
                if let root = environment["SILKWIRE_ISOLATED_ROOT"], rmdir(root + "/Library") == 0 { print("    removed the empty Library folder the previous process left (before \(step))") }
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
                child.environment = environment.merging(["ARIADNE_SAVED_PHASE": step, "ARIADNE_SAVED_SITE": site, "ARIADNE_SAVED_PREFS": prefs.path,
                                                         "ARIADNE_SAVED_LIBRARY": library.path]) { $1 }
                let pipe = Pipe(); child.standardOutput = pipe; child.standardError = pipe
                let started = Date()
                try child.run(); child.waitUntilExit()
                let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                print(output.split(separator: "\n").filter { !$0.contains("WebContent[") && !$0.contains("GPU[") && !$0.contains("Networking[") }.map { "    [\(step)] " + $0 }.joined(separator: "\n"))
                let childFailures = output.split(separator: "\n").filter { $0.hasPrefix("FAIL") }.count
                let passes = output.split(separator: "\n").filter { $0.hasPrefix("PASS") }.count
                check(child.terminationStatus == 0 && childFailures == 0 && passes > 0,
                      "the \(step) process passes its \(passes + childFailures) checks and exits \(child.terminationStatus) after \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            }
            let requests = server.requests
            print("    pages served: \(requests.joined(separator: " "))")
            check(requests.filter { $0 == "/bookmark-test" }.count == 2 && requests.last == "/bookmark-test",
                  "the server saw “Bookmark test” loaded twice, once typed before the quit and last from the bar after the reopen")
            check(requests.filter { $0 == "/elsewhere" }.count == 2, "“Somewhere else” loaded twice: before the quit, and as the last page after the reopen")
            let file = URL(fileURLWithPath: prefs.path + ".plist")
            let plist = (try? Data(contentsOf: file)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
            let savedOnDisk = (plist?[AriadneSavedPages.key] as? Data).flatMap { try? JSONDecoder().decode([AriadneSavedPage].self, from: $0) }
            check(savedOnDisk?.map(\.title) == ["Bookmark test"] && savedOnDisk?.first?.url.absoluteString == "http://\(site)/bookmark-test",
                  "the preferences file on disk holds the one saved page (\(savedOnDisk?.map { "\($0.title) \($0.url.absoluteString)" } ?? ["none"]))")
            print("\(checks - failures)/\(checks) checks passed")
            if failures > 0 { print("\(failures) FAILED"); exit(1) }
            exit(0)
        }

        // MARK: 1 and 2. A child: the app's room window, with Ariadne's settings in the shared file
        guard let site = environment["ARIADNE_SAVED_SITE"], let prefsPath = environment["ARIADNE_SAVED_PREFS"], let libraryPath = environment["ARIADNE_SAVED_LIBRARY"],
              prefsPath.hasPrefix(tmp.path + "/"), libraryPath.hasPrefix(tmp.path + "/") else {
            print("FAIL: the child needs a site, and a preferences file and library inside this run's folder"); exit(1)
        }
        guard let prefs = UserDefaults(suiteName: prefsPath) else { print("FAIL: the preferences file couldn't be opened"); exit(1) }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        func pump(_ seconds: Double = 0.1) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
        }
        @discardableResult func wait(_ seconds: Double = 15, _ done: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !done(), Date() < end { pump(0.05) }
            return done()
        }

        let library = URL(fileURLWithPath: libraryPath, isDirectory: true)
        let files = FileManager.default
        if !files.fileExists(atPath: library.appendingPathComponent("workspace.json").path) {
            var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude"]; project.autoPlaceholder = false
            var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
            for index in 0..<10 {
                let author = index % 2 == 0 ? "Jason" : "Claude"
                team.messages.append(Message(author: author, text: "Team room message \(index + 1). Enough words to wrap onto a second line in a room this wide.",
                                             state: author == "Jason" ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(index - 300) * 60)))
            }
            var preferences = WorkspacePreferences()
            preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
            var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
            workspace.environment = "staging"
            try files.createDirectory(at: library, withIntermediateDirectories: true)
            try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        }
        let env = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { _, _ in FixtureTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        guard store.storageError == nil, let team = store.conversations.first else { throw nativeFailure("fixture library: \(store.storageError ?? "no room")") }
        let defaults = SilkwireDefaults.store
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        // Ariadne's settings (saved pages, the last page) in the file this run shares between its processes.
        AriadneBrowser.testDefaults = prefs
        let dataStore = WKWebsiteDataStore.nonPersistent()
        var webPages: [AriadneWebPage] = []
        var openedOutside: [URL] = []
        AriadneBrowser.testPageFactory = { let page = AriadneWebPage(dataStore: dataStore); page.openOutside = { openedOutside.append($0) }; webPages.append(page); return page }

        AgentTestWorkbench.recording = true
        let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 2000, height: 1000)
        let window = SavedWebKitWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFront(nil) // parked off every screen by AgentTestOffscreen
        for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.3) }
        guard let browser = AriadneBrowser.lastMade, let drawers = AgentTestWorkbench.library else { throw nativeFailure("the window's Ariadne wasn't made") }
        browser.openOutside = { openedOutside.append($0) }
        check(browser.saved === AriadneSavedPages.list(for: prefs), "the window's Ariadne keeps its saved pages in this run's preferences file")
        drawers.setDrawer(.ariadne, open: true)
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }

        func picture(_ name: String) {
            guard let shots, let page = browser.shownPage as? AriadneWebPage else { return }
            let snapshot = Box<NSImage>(), done = Box<Bool>()
            page.webView.takeSnapshot(with: nil) { image, _ in snapshot.value = image; done.value = true }
            wait(10) { done.value != nil }
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            let image = NSImage(size: host.bounds.size)
            image.lockFocus()
            rep.draw(in: host.bounds)
            if let shot = snapshot.value {
                let frame = page.webView.convert(page.webView.bounds, to: host)
                shot.draw(in: host.isFlipped ? NSRect(x: frame.minX, y: host.bounds.height - frame.maxY, width: frame.width, height: frame.height) : frame)
            }
            image.unlockFocus()
            if let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: shots.appendingPathComponent(name + ".png"))
            }
        }
        func showing(_ title: String) -> Bool { browser.state.title == title && !browser.state.isLoading }

        if phase == "save" {
            check(browser.saved.pages.isEmpty && AgentTestWorkbench.shown["ariadne.savedBar"] == nil && AgentTestWorkbench.shown["ariadne.star"] != nil,
                  "first launch: nothing saved, no bar, a star in the address bar")
            _ = browser.go(site + "/bookmark-test")
            check(wait(30) { showing("Bookmark test") }, "the disposable local page “Bookmark test” loads (title \"\(browser.state.title)\", notice \(browser.notice?.text ?? "none"))")
            browser.focusPage(); pump(0.5)
            check(browser.keyboardInPage(window), "the keyboard is in the web page")
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, characters: "d", charactersIgnoringModifiers: "d", isARepeat: false, keyCode: 2) { NSApp.postEvent(event, atStart: false) }
            }
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
            check(browser.currentSaved?.title == "Bookmark test" && browser.saved.pages.count == 1, "⌘D saves it as “Bookmark test”; the star fills")
            check(AgentTestWorkbench.shown["ariadne.saved.0"] != nil, "the saved pages bar shows it inside Ariadne's drawer")
            picture("ariadne-saved-webkit-1-saved")
            _ = browser.go(site + "/elsewhere")
            check(wait(30) { showing("Somewhere else") } && browser.currentSaved == nil, "another page opens; its star is empty")
            check(prefs.string(forKey: Ariadne.lastPageKey) == "http://\(site)/elsewhere", "Ariadne remembers “Somewhere else” as the last page")
            print("    quitting (NSApplication terminate)")
            print("\(checks - failures)/\(checks) checks passed")
            store.shutdown()
            NSApp.terminate(nil)
            exit(failures == 0 ? 0 : 1) // terminate ends the process; this line is only a backstop
        }

        // phase == "reopen"
        check(browser.saved.pages.map(\.title) == ["Bookmark test"] && browser.saved.pages.first?.url.absoluteString == "http://\(site)/bookmark-test",
              "after the reopen, “Bookmark test” is still saved (\(browser.saved.pages.map(\.title)))")
        check(wait(30) { showing("Somewhere else") }, "Ariadne reopens on the last page, “Somewhere else” (title \"\(browser.state.title)\")")
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); pump(0.3) }
        guard let chip = AgentTestWorkbench.shown["ariadne.saved.0"] else {
            check(false, "the bar shows “Bookmark test” after the reopen"); print("\(checks - failures)/\(checks) checks passed"); exit(1)
        }
        check(true, "the bar shows “Bookmark test” after the reopen")
        picture("ariadne-saved-webkit-2-reopened")
        let point = NSPoint(x: chip.midX, y: host.bounds.height - chip.midY)
        var clicks = 0
        let started = Date()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) { NSApp.postEvent(event, atStart: false) }
            pump(0.1)
        }
        clicks += 1
        check(wait(30) { showing("Bookmark test") } && browser.state.url?.absoluteString == "http://\(site)/bookmark-test" && browser.currentSaved != nil,
              "\(clicks) mouse click on “Bookmark test” opens it (\(String(format: "%.1f", Date().timeIntervalSince(started))) s, title \"\(browser.state.title)\")")
        check(webPages.count == 1, "it opens in Ariadne's one page: no new tab or window (\(webPages.count) page)")
        for _ in 0..<2 { host.layoutSubtreeIfNeeded(); pump(0.3) }
        picture("ariadne-saved-webkit-3-opened")
        check(openedOutside.isEmpty, "nothing was opened outside the test")
        print("\(checks - failures)/\(checks) checks passed")
        store.shutdown()
        exit(failures == 0 ? 0 : 1)
    }
}
