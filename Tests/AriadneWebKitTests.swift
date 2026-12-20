import AppKit
import SwiftUI
import WebKit
import Foundation

// Ariadne 1 (Dec 5): the real WebKit page. Scripts/test.swift reports this suite UNAVAILABLE (WebKit's
// helpers start outside the test process, so its storage and network can't be confined); it's run
// on its own by the handoff's run-webkit.sh, inside a test-only app bundle
// (app.silkwire.ariadne-webkit-test), so nothing it does is filed under Silkwire's own names.
//
// Every page comes from a small server this test runs on 127.0.0.1; the only other address it
// names is http://ariadne-ats-probe.invalid/ (a reserved name that can never resolve) to see whether
// macOS refuses a plain-http site before looking it up. Website data lives in a store that's
// forgotten when the test ends, except the persistence check, which uses a test-only store and
// deletes it at the end. Nothing opens outside the test: hand-offs to other apps are recorded.
//
// 1. Loading: a typed local address opens over http, the toolbar follows, the site's cookie is kept.
// 2. Links (real mouse clicks in the page): a link, Back and Forward; a link that asks for a new
//    window opens in the same page; ⌘-click goes to Jason's own browser; a mail link waits for
//    Open; a local-file link opens nothing.
// 3. A download is saved where the save step says, with a notice.
// 4. A page's confirm() shows as a sheet naming the site, and the page gets the answer.
// 5. Plain http to a public site: what macOS does (reported).
// 6. The last page reopens in a new browser; Clear Website Data removes the site's cookie.
// 7. Sign-ins kept between launches: a persistent store, written by one process and read by the next.

private final class Box<T> { var value: T? }

/// A tiny HTTP/1.1 server on 127.0.0.1 (a free port), answering GETs from a fixed table.
private final class LoopbackServer: @unchecked Sendable {
    struct Reply { var status = "200 OK"; var headers: [String] = ["Content-Type: text/html; charset=utf-8"]; var body: Data }
    let port: UInt16
    private let socket: Int32
    private let routes: [String: Reply]
    private let lock = NSLock()
    private var seen: [String] = []
    var requests: [String] { lock.lock(); defer { lock.unlock() }; return seen }

    init(routes: [String: Reply]) throws {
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
        let thread = Thread { [self] in self.acceptLoop() }
        thread.start()
    }
    /// Each connection on its own thread: WebKit opens a spare connection ahead of a click and may
    /// send nothing on it, so one connection must never hold up the next.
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
            // A spare connection closed without a request: nothing to answer or count.
            guard let path = line.split(separator: " ").dropFirst().first.map(String.init) else { close(client); return }
            lock.lock(); seen.append(path); lock.unlock()
            let reply = routes[path] ?? Reply(status: "404 Not Found", body: Data("Not here".utf8))
            var head = "HTTP/1.1 \(reply.status)\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n"
            for header in reply.headers { head += header + "\r\n" }
            let bytes = Data((head + "\r\n").utf8) + reply.body
            _ = bytes.withUnsafeBytes { write(client, $0.baseAddress, bytes.count) }
            close(client)
    }
}

private final class WebKitTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct AriadneWebKitTests {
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
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        func pump(_ seconds: Double = 0.1) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
        }
        @discardableResult func wait(_ seconds: Double = 10, _ done: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !done(), Date() < end { pump(0.05) }
            return done()
        }
        let tmp = SilkwireTemporary.directory
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_ARIADNE_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        // A persistent store only this test uses (never Ariadne's own, Ariadne.websiteDataID).
        let persistentTestID = UUID(uuidString: "0A51E7B2-5C1D-4F7E-9B8E-7D0F2C9A1E33")!

        // The site: a home page that sets a cookie and links every case, and the pages they lead to.
        func html(_ title: String, _ body: String) -> Data {
            Data("""
            <!doctype html><html><head><meta charset="utf-8"><title>\(title)</title>
            <style>body{font:16px -apple-system,sans-serif;margin:36px;color:#1d1d1f;background:#fbfbfd}a{display:inline-block;margin:6px 0;padding:6px 10px;border:1px solid #c7c7cc;border-radius:8px;color:#0b57d0;text-decoration:none}h1{font-size:26px}</style>
            </head><body>\(body)</body></html>
            """.utf8)
        }
        let home = html("Ariadne Test Home", """
            <h1>Ariadne's test page</h1><p>Served from this Mac (127.0.0.1) by the test. Nothing here leaves the machine.</p>
            <p><a id="next" href="/next">Next page</a></p>
            <p><a id="blank" href="/blank" target="_blank">A link that asks for a new window</a></p>
            <p><a id="mail" href="mailto:someone@example.invalid">A mail link</a></p>
            <p><a id="file" href="file:///etc/hosts">A local file</a></p>
            <p><a id="dl" href="/report.txt">A download</a></p>
            """)
        var homeReply = LoopbackServer.Reply(body: home)
        homeReply.headers.append("Set-Cookie: ariadne-test=remembered; Path=/; Max-Age=86400")
        let server = try LoopbackServer(routes: [
            "/": homeReply,
            "/next": .init(body: html("Next Page", "<h1>Next page</h1><p>Back should return to the test page.</p>")),
            "/blank": .init(body: html("Opened From Blank", "<h1>Opened in the same page</h1>")),
            "/report.txt": .init(headers: ["Content-Type: text/plain", "Content-Disposition: attachment; filename=\"ariadne-report.txt\""], body: Data("hello from Ariadne's test server\n".utf8)),
        ])
        let site = "127.0.0.1:\(server.port)"
        print("    loopback site: http://\(site)/")

        // MARK: 7. Persistence across launches (child processes)
        let phase = ProcessInfo.processInfo.environment["ARIADNE_WEBKIT_PHASE"] ?? "main"
        if phase == "persist-write" {
            let store = WKWebsiteDataStore(forIdentifier: persistentTestID)
            let page = AriadneWebPage(dataStore: store)
            let browser = AriadneBrowser(defaults: IsolatedDefaults.make(), makePage: { page })
            browser.openOutside = { _ in }
            _ = browser.go(site + "/")
            let loaded = wait(15) { browser.state.title == "Ariadne Test Home" && !browser.state.isLoading }
            let cookies = Box<[HTTPCookie]>()
            var found = false
            let until = Date().addingTimeInterval(10)
            while !found, Date() < until {
                cookies.value = nil
                store.httpCookieStore.getAllCookies { cookies.value = $0 }
                wait(3) { cookies.value != nil }
                found = cookies.value?.contains { $0.name == "ariadne-test" } == true
                if !found { pump(0.3) }
            }
            pump(3) // let WebKit write the cookie to disk before this process ends
            print("persist-write loaded=\(loaded) cookie=\(found)")
            exit(loaded && found ? 0 : 1)
        }
        if phase == "persist-read" {
            let store = WKWebsiteDataStore(forIdentifier: persistentTestID)
            let cookies = Box<[HTTPCookie]>()
            store.httpCookieStore.getAllCookies { cookies.value = $0 }
            wait(10) { cookies.value != nil }
            let found = cookies.value?.contains { $0.name == "ariadne-test" && $0.value == "remembered" } == true
            print("persist-read cookie=\(found)")
            // Delete the test-only store now that the check is done.
            let removed = Box<Bool>()
            WKWebsiteDataStore.remove(forIdentifier: persistentTestID) { error in
                if let error { print("    removing the test store: \(error.localizedDescription)") }
                removed.value = error == nil
            }
            wait(10) { removed.value != nil }
            // Removal can be refused while WebKit's network process still holds the store; it lives in
            // this run's synthetic home either way, which is deleted with the run.
            print("persist-read removed=\(removed.value == true)")
            exit(found ? 0 : 1)
        }

        // MARK: 1. Loading
        let store = WKWebsiteDataStore.nonPersistent()
        let downloads = tmp.appendingPathComponent("Ariadne Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        var openedOutside: [URL] = []
        var pages: [AriadneWebPage] = []
        let defaults = IsolatedDefaults.make()
        func makePage() -> AriadneWebPage {
            let page = AriadneWebPage(dataStore: store)
            page.downloadDestination = { name, _ in downloads.appendingPathComponent(name) }
            page.openOutside = { openedOutside.append($0) }
            pages.append(page)
            return page
        }
        var cleared = 0
        let browser = AriadneBrowser(defaults: defaults, makePage: { makePage() }, clearWebsiteData: {
            cleared += 1
            await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        })
        browser.openOutside = { openedOutside.append($0) }

        let host = NSHostingView(rootView: AnyView(AriadneDrawer(browser: browser, close: {}).frame(width: 960, height: 720)
            .panelDrawerChrome().environment(\.colorScheme, .light)))
        host.frame = NSRect(x: 0, y: 0, width: 960, height: 720)
        let window = WebKitTestWindow(contentRect: host.bounds, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderFront(nil) // parked off every screen by AgentTestOffscreen
        pump(0.5)

        check(browser.go(site + "/"), "typing \(site)/ in the address bar starts a load")
        let loaded = wait(15) { browser.state.title == "Ariadne Test Home" && !browser.state.isLoading }
        check(loaded, "the local test page loads over plain http (title \"\(browser.state.title)\", notice \(browser.notice?.text ?? "none"))")
        guard loaded, let page = pages.first else {
            print("\(checks - failures)/\(checks) checks passed"); print("STOP: the test page didn't load; the rest needs it."); exit(1)
        }
        check(browser.state.url?.absoluteString == "http://\(site)/" && !browser.state.secure && !browser.state.canGoBack,
              "the toolbar follows the page: its address, not secure (http), nothing to go Back to")
        check(defaults.string(forKey: Ariadne.lastPageKey) == "http://\(site)/", "the page is remembered as the last page")
        let cookies = Box<[HTTPCookie]>()
        store.httpCookieStore.getAllCookies { cookies.value = $0 }
        wait { cookies.value != nil }
        check(cookies.value?.contains { $0.name == "ariadne-test" } == true, "the site's cookie is kept in Ariadne's store")
        let agent = Box<String>(), agentDone = Box<Bool>()
        page.webView.evaluateJavaScript("navigator.userAgent") { value, _ in agent.value = value as? String; agentDone.value = true }
        wait { agentDone.value != nil }
        check(agent.value?.hasSuffix(" " + Ariadne.applicationNameForUserAgent) == true, "the page names Safari's version in its user agent (\(agent.value ?? "none"))")
        check(page.webView.window === window && page.webView.frame.width > 900, "the page shows in the drawer (\(Int(page.webView.frame.width)) pt wide)")

        // A picture of the drawer with the real page in it (WebKit draws out of process, so its
        // snapshot is laid into the drawer's picture where the page sits).
        func drawerPicture(_ name: String) {
            guard let shots else { return }
            try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            let snapshot = Box<NSImage>(), done = Box<Bool>()
            page.webView.takeSnapshot(with: nil) { image, _ in snapshot.value = image; done.value = true }
            wait { done.value != nil }
            let picture = NSImage(size: host.bounds.size)
            picture.lockFocus()
            rep.draw(in: host.bounds)
            if let image = snapshot.value {
                let frame = page.webView.convert(page.webView.bounds, to: host)
                let rect = host.isFlipped ? NSRect(x: frame.minX, y: host.bounds.height - frame.maxY, width: frame.width, height: frame.height) : frame
                image.draw(in: rect)
            }
            picture.unlockFocus()
            if let tiff = picture.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: shots.appendingPathComponent(name + ".png"))
            }
        }
        drawerPicture("webkit-drawer-home")

        // MARK: 2. Links, clicked with the mouse
        func rect(_ id: String) -> CGRect? {
            let answer = Box<[Double]>(), done = Box<Bool>()
            page.webView.evaluateJavaScript("(() => { const r = document.getElementById('\(id)').getBoundingClientRect(); return [r.left, r.top, r.width, r.height]; })()") { value, _ in
                answer.value = (value as? [NSNumber])?.map(\.doubleValue); done.value = true
            }
            wait { done.value != nil }
            guard let a = answer.value, a.count == 4 else { return nil }
            return CGRect(x: a[0], y: a[1], width: a[2], height: a[3])
        }
        func click(_ id: String, flags: NSEvent.ModifierFlags = []) {
            guard let r = rect(id) else { check(false, "found #\(id) on the page"); return }
            let web = page.webView
            let local = NSPoint(x: r.midX, y: web.isFlipped ? r.midY : web.bounds.height - r.midY)
            let point = web.convert(local, to: nil)
            // Straight to the page: an inactive app's window keeps a plain first click for itself
            // (it would bring the app forward), and only ⌘-clicks reach a background window's view.
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { continue }
                if type == .leftMouseDown { web.mouseDown(with: event) } else { web.mouseUp(with: event) }
                pump(0.05)
            }
        }
        func onHome() -> Bool { browser.state.title == "Ariadne Test Home" && !browser.state.isLoading }

        page.webView.window?.makeFirstResponder(page.webView); pump(0.3)
        var started = Date()
        click("next")
        check(wait(30) { browser.state.title == "Next Page" && !browser.state.isLoading }, "clicking a link opens it (title \"\(browser.state.title)\", \(String(format: "%.1f", Date().timeIntervalSince(started))) s)")
        check(browser.state.canGoBack && !browser.state.canGoForward, "Back is ready after following a link")
        browser.back()
        check(wait(10, onHome) && browser.state.canGoForward, "Back returns to the test page; Forward is ready")
        browser.forward()
        check(wait { browser.state.title == "Next Page" && !browser.state.isLoading }, "Forward goes to the next page again")
        browser.back(); wait(10, onHome)

        started = Date()
        click("blank")
        check(wait { browser.state.title == "Opened From Blank" && !browser.state.isLoading } && pages.count == 1,
              "a link that asks for a new window opens in the same page (title \"\(browser.state.title)\", \(pages.count) page, \(String(format: "%.1f", Date().timeIntervalSince(started))) s)")
        browser.back(); wait(10, onHome)

        let before = openedOutside.count
        click("next", flags: .command)
        wait(3) { openedOutside.count > before }
        pump(0.5)
        check(openedOutside.last == URL(string: "http://\(site)/next") && onHome(), "⌘-click on a link hands it to Jason's own browser; the page stays")

        browser.notice = nil
        let outsideBeforeMail = openedOutside.count
        click("mail")
        check(wait(5) { browser.notice?.action == .openOtherApp(URL(string: "mailto:someone@example.invalid")!) } && openedOutside.count == outsideBeforeMail && onHome(),
              "a mail link waits for Open and opens nothing on its own (notice: \(browser.notice?.text ?? "none"))")
        browser.notice = nil

        let requestsBeforeFile = server.requests.count
        click("file")
        pump(1.5)
        check(onHome() && browser.state.url?.scheme == "http" && server.requests.count == requestsBeforeFile,
              "a link to a local file opens nothing; the page stays (notice: \(browser.notice?.text ?? "none, WebKit refused it first"))")
        check(!browser.go("file:///etc/hosts") && browser.notice?.text == Ariadne.refusedNotWeb && onHome(), "typing a local file's address is refused")
        browser.notice = nil

        // MARK: 3. A download
        started = Date()
        click("dl")
        let saved = downloads.appendingPathComponent("ariadne-report.txt")
        check(wait(30) { browser.notice?.action == .showFile(saved) }, "a download is saved where the save step said, with a notice (\(browser.notice?.text ?? "none"), \(String(format: "%.1f", Date().timeIntervalSince(started))) s; state \(browser.state.title) loading \(browser.state.isLoading))")
        check((try? String(contentsOf: saved, encoding: .utf8)) == "hello from Ariadne's test server\n", "the saved file has the site's bytes")
        check(onHome(), "the page stays put while it downloads")
        browser.notice = nil

        // MARK: 4. A page's confirm() as a sheet naming the site
        let answer = Box<Any>(), answered = Box<Bool>()
        page.webView.evaluateJavaScript("confirm('Keep going?')") { value, _ in answer.value = value; answered.value = true }
        let sheetShown = wait(5) { window.attachedSheet != nil }
        func texts(_ view: NSView?) -> [String] {
            guard let view else { return [] }
            return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap { texts($0) }
        }
        let sheetTexts = texts(window.attachedSheet?.contentView)
        check(sheetShown && sheetTexts.contains("127.0.0.1 says") && sheetTexts.contains("Keep going?"), "a page's confirm() is a sheet that names the site (\(sheetTexts))")
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
        check(wait(5) { answered.value != nil } && (answer.value as? Bool) == true, "the page gets the answer (OK is true)")

        // MARK: 5. Plain http to a public site
        browser.notice = nil
        _ = browser.go("http://ariadne-ats-probe.invalid/")
        let probed = wait(15) { browser.notice != nil }
        let insecure = browser.notice?.text.contains("isn't secure") == true
        print("    INFO plain http to a public site: \(insecure ? "macOS refused it before any lookup (App Transport Security); Ariadne offers Open in Your Browser" : "macOS allowed it; the lookup failed: \(browser.notice?.text ?? "no notice")")")
        check(probed, "a plain-http public site gets a notice either way, no hang")
        browser.notice = nil
        browser.back(); wait(10, onHome)

        // MARK: 6. The last page after a relaunch, and Clear Website Data
        let relaunched = AriadneBrowser(defaults: defaults, makePage: { makePage() }, clearWebsiteData: {
            cleared += 1
            await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        })
        relaunched.openOutside = { openedOutside.append($0) }
        relaunched.drawerOpened()
        check(wait { relaunched.state.title == "Ariadne Test Home" && !relaunched.state.isLoading }, "a new browser (a relaunch) reopens the last page")
        let finished = Box<Bool>()
        Task { @MainActor in await browser.clearEverything(); finished.value = true }
        wait { finished.value != nil }
        let after = Box<[HTTPCookie]>()
        store.httpCookieStore.getAllCookies { after.value = $0 }
        wait { after.value != nil }
        check(cleared == 1 && after.value?.contains { $0.name == "ariadne-test" } == false && browser.page == nil && defaults.string(forKey: Ariadne.lastPageKey) == nil,
              "Clear Website Data removes the site's cookie, the page and the last page")

        // MARK: 7. Persistence: one process writes, the next reads
        for step in ["persist-write", "persist-read"] {
            // Each process proves its own storage root at its first line by making the root's probe
            // file; the one this process made goes first, or the next one would STOP on it.
            if let token = ProcessInfo.processInfo.environment["SILKWIRE_ISOLATED_TOKEN"] {
                try? FileManager.default.removeItem(at: tmp.appendingPathComponent("isolation-probe-" + token))
            }
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            child.environment = ProcessInfo.processInfo.environment.merging(["ARIADNE_WEBKIT_PHASE": step]) { $1 }
            let pipe = Pipe(); child.standardOutput = pipe; child.standardError = pipe
            try child.run(); child.waitUntilExit()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            print(output.split(separator: "\n").map { "    [\(step)] " + $0 }.joined(separator: "\n"))
            check(child.terminationStatus == 0, step == "persist-write" ? "one process signs in (its cookie is stored in a persistent store)" : "the next process finds the cookie: sign-ins are kept between launches")
        }
        check(openedOutside.allSatisfy { $0.host == "127.0.0.1" }, "nothing was handed outside the test except the recorded ⌘-click")

        print("    pages served: \(server.requests.joined(separator: " "))")
        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        exit(0)
    }
}
