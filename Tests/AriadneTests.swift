import AppKit
import SwiftUI
import Foundation
import CryptoKit

// Ariadne 1 (Dec 5): a web browser in a drawer, opened from the rail like Alexandria, Future and
// Workbench. This suite never starts WebKit (the test runner can't confine its helpers): the
// browser gets a stand-in page, a view that holds the keyboard and records what it was asked.
// AriadneWebKitTests checks the real WebKit page separately.
// 1. The address bar's rules: what's a site, what's a search, what's refused or asked about.
// 2. Where a page may go, and what a failed load says.
// 3. The browser with a stand-in page: opening, Back/Forward, notices, the last page after a
//    relaunch, closing (sound stops, page stays), Clear Website Data.
// 4. The real window (ConversationView) drawn offscreen with synthetic rooms: the rail button and
//    ⌥⌘A, the drawer's placement (Future's), width, grip and narrow window, the keyboard (address
//    bar on open, Return puts it in the page, Esc in the page stays there, Esc elsewhere closes,
//    ⌘L ⌘[ ⌘R), and the page kept while the drawer is closed or another drawer is open.
// No provider is contacted, nothing is sent, nothing opens outside the test, and Jason's library
// and sign-ins are never touched.

@MainActor private final class AriadneFixtureTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-ariadne-tests-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Ariadne fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class AriadneTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// The stand-in page: a view that can hold the keyboard and draws a synthetic page, and a record of
/// what the browser asked for. Its history works like a browser's (load drops the forward pages).
@MainActor private final class StandInPage: AriadnePage {
    final class PageView: NSView {
        var keys: [UInt16] = []
        var heading = "A synthetic page"
        override var acceptsFirstResponder: Bool { true }
        override var isFlipped: Bool { true }
        override func keyDown(with event: NSEvent) { keys.append(event.keyCode) }
        override func draw(_ dirtyRect: NSRect) {
            NSColor(calibratedRed: 0.96, green: 0.96, blue: 0.97, alpha: 1).setFill(); bounds.fill()
            NSColor(calibratedRed: 0.20, green: 0.32, blue: 0.62, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: bounds.width, height: 56).fill()
            let big: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 26, weight: .semibold), .foregroundColor: NSColor(calibratedWhite: 0.12, alpha: 1)]
            let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor(calibratedWhite: 0.35, alpha: 1)]
            heading.draw(at: NSPoint(x: 32, y: 88), withAttributes: big)
            "Drawn by the test's stand-in page. WebKit isn't started in this suite.".draw(at: NSPoint(x: 32, y: 132), withAttributes: small)
            for row in 0..<8 { NSColor(calibratedWhite: 0.86, alpha: 1).setFill(); NSRect(x: 32, y: 176 + CGFloat(row) * 26, width: max(0, bounds.width - 64 - CGFloat(row % 3) * 80), height: 12).fill() }
        }
    }
    let pageView = PageView()
    var view: NSView { pageView }
    weak var events: AriadnePageEvents?
    var calls: [String] = []
    private var history: [URL] = []
    private var index = -1

    func load(_ url: URL) {
        calls.append("load " + url.absoluteString)
        history = Array(history.prefix(index + 1)) + [url]; index = history.count - 1
        emit()
    }
    func goBack() { calls.append("back"); if index > 0 { index -= 1; emit() } }
    func goForward() { calls.append("forward"); if index < history.count - 1 { index += 1; emit() } }
    func reload() { calls.append("reload") }
    func stopLoading() { calls.append("stop") }
    func pauseMedia() { calls.append("pause") }
    private func emit() {
        let url = history[index]
        var state = AriadnePageState()
        state.url = url; state.title = "Synthetic page \(index + 1) · " + (url.host ?? "")
        state.canGoBack = index > 0; state.canGoForward = index < history.count - 1
        state.secure = url.scheme == "https"
        pageView.heading = state.title; pageView.needsDisplay = true
        events?.pageCommitted()
        events?.pageChanged(state)
    }
}

@main struct AriadneTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }

        // Nothing in this suite may open anything outside it, or start WebKit.
        var standIns: [StandInPage] = []
        AriadneBrowser.testPageFactory = { let page = StandInPage(); standIns.append(page); return page }
        var clearedData = 0
        AriadneBrowser.testClearWebsiteData = { clearedData += 1 }
        var openedOutside: [URL] = []

        // MARK: 1. The address bar's rules
        func page(_ text: String) -> URL? { if case .page(let url) = Ariadne.resolve(text) { return url }; return nil }
        func search(_ text: String) -> URL? { if case .search(let url) = Ariadne.resolve(text) { return url }; return nil }
        func refused(_ text: String) -> Bool { if case .refused = Ariadne.resolve(text) { return true }; return false }
        func otherApp(_ text: String) -> URL? { if case .otherApp(let url) = Ariadne.resolve(text) { return url }; return nil }
        check(Ariadne.resolve("") == .empty && Ariadne.resolve("   \n") == .empty, "address: nothing typed does nothing")
        let pages: [(String, String)] = [
            ("example.com", "https://example.com"),
            ("  example.com  ", "https://example.com"),
            ("https://example.com/a?b=1#c", "https://example.com/a?b=1#c"),
            ("http://example.com", "http://example.com"),
            ("docs.swift.org/swift-book", "https://docs.swift.org/swift-book"),
            ("www.example.co.uk", "https://www.example.co.uk"),
            ("xn--bcher-kva.example", "https://xn--bcher-kva.example"),
            ("example.com:8443/x", "https://example.com:8443/x"),
            ("localhost", "http://localhost"),
            ("localhost:3000", "http://localhost:3000"),
            ("127.0.0.1:8080/admin", "http://127.0.0.1:8080/admin"),
            ("192.168.1.20", "http://192.168.1.20"),
            ("[::1]:8080", "http://[::1]:8080"),
            ("printer.local", "http://printer.local"),
            ("about:blank", "about:blank"),
        ]
        for (typed, expected) in pages {
            check(page(typed)?.absoluteString == expected, "address: \"\(typed)\" opens \(expected) (got \(String(describing: Ariadne.resolve(typed))))")
        }
        let searches: [(String, String)] = [
            ("how tall is mount everest", "https://www.google.com/search?q=how%20tall%20is%20mount%20everest"),
            ("c++ & rust", "https://www.google.com/search?q=c%2B%2B%20%26%20rust"),
            ("swiftui", "https://www.google.com/search?q=swiftui"),
            ("1.5", "https://www.google.com/search?q=1.5"),
            ("what is example.com", "https://www.google.com/search?q=what%20is%20example.com"),
            ("100%", "https://www.google.com/search?q=100%25"),
        ]
        for (typed, expected) in searches {
            check(search(typed)?.absoluteString == expected, "address: \"\(typed)\" is a search (\(String(describing: Ariadne.resolve(typed))))")
        }
        for typed in ["mailto:someone@example.com", "tel:555", "zoommtg://zoom.us/join?confno=1", "facetime:someone@example.com"] {
            check(otherApp(typed) != nil, "address: \"\(typed)\" is a link for another app, asked about first")
        }
        for typed in ["file:///etc/hosts", "FILE:///etc/hosts", "javascript:alert(1)", "data:text/html,hi", "blob:https://example.com/x", "about:config",
                      "https://user:secret@example.com", "https://", "ftp://example.com", "view-source:https://example.com", String(repeating: "a", count: 9_000) + ".com"] {
            check(refused(typed), "address: \"\(typed.prefix(40))\" is refused")
        }
        check(Ariadne.hostAndPort("tel:555") == nil && Ariadne.hostAndPort("localhost:99999") == nil && Ariadne.hostAndPort("example.com:80")?.port == 80,
              "address: host:port needs a site, localhost or an IP, and a real port")

        // MARK: 2. Where a page may go; what a failed load says
        func url(_ text: String) -> URL { URL(string: text)! }
        check(Ariadne.route(url("https://example.com"), mainFrame: true) == .allow && Ariadne.route(url("http://example.com"), mainFrame: false) == .allow
              && Ariadne.route(url("about:blank"), mainFrame: true) == .allow && Ariadne.route(url("blob:https://example.com/1"), mainFrame: true) == .allow,
              "route: web pages, blank pages and a page's own blob: addresses load")
        check(Ariadne.route(url("data:text/html,hi"), mainFrame: true) == .refuse && Ariadne.route(url("data:text/html,hi"), mainFrame: false) == .allow,
              "route: data: only inside a page, never as the page")
        check(Ariadne.route(url("file:///etc/hosts"), mainFrame: true) == .refuse && Ariadne.route(url("file:///etc/hosts"), mainFrame: false) == .refuse,
              "route: local files are refused, as the page or inside it")
        check(Ariadne.route(url("mailto:a@example.com"), mainFrame: true) == .otherApp(url("mailto:a@example.com")) && Ariadne.route(url("zoommtg://x"), mainFrame: false) == .refuse,
              "route: a link for another app is asked about when it's the page, refused inside a frame")
        let failing = url("https://example.com/missing")
        func failure(_ domain: String, _ code: Int, _ at: URL? = nil) -> NSError {
            NSError(domain: domain, code: code, userInfo: at.map { [NSURLErrorFailingURLErrorKey: $0, NSLocalizedDescriptionKey: "Synthetic failure"] } ?? [NSLocalizedDescriptionKey: "Synthetic failure"])
        }
        check(AriadneWebPage.notice(for: failure(NSURLErrorDomain, NSURLErrorCancelled), page: failing) == nil
              && AriadneWebPage.notice(for: failure("WebKitErrorDomain", 102), page: failing) == nil,
              "failure: a stopped load or one that became a download says nothing")
        let insecure = AriadneWebPage.notice(for: failure(NSURLErrorDomain, NSURLErrorAppTransportSecurityRequiresSecureConnection, url("http://example.com/")), page: nil)
        check(insecure?.action == .openOutside(url("http://example.com/")) && insecure?.text.contains("isn't secure") == true,
              "failure: an http page macOS refused offers to open it in Jason's own browser")
        let other = AriadneWebPage.notice(for: failure(NSURLErrorDomain, NSURLErrorCannotFindHost, failing), page: nil)
        check(other?.action == .retry(failing) && other?.text.contains("example.com") == true, "failure: any other failure names the site and offers Try Again")
        check(AriadneWebPage.notice(for: failure(NSURLErrorDomain, NSURLErrorCannotFindHost, url("file:///x")), page: nil)?.action == AriadneNotice.Action.none,
              "failure: no Try Again or Open for a non-web address")
        check(!Ariadne.safeFileName("../../etc/passwd").contains("/") && !Ariadne.safeFileName(".hidden").hasPrefix(".") && Ariadne.safeFileName("  ") == "Download",
              "downloads: a site's file name can't pick a folder or hide the file")
        check(Ariadne.applicationNameForUserAgent.hasPrefix("Version/") && Ariadne.applicationNameForUserAgent.hasSuffix("Safari/605.1.15"),
              "user agent names Safari's version on this Mac (\(Ariadne.applicationNameForUserAgent))")
        check(Ariadne.width(detailWidth: 3000, preferred: 960) == 960 && Ariadne.width(detailWidth: 3200, preferred: 5000) == Ariadne.maximumWidth
              && Ariadne.width(detailWidth: 3000, preferred: 10) == Ariadne.minimumWidth
              && Ariadne.width(detailWidth: 900, preferred: 960) == PanelDrawer.width(detailWidth: 900, wanted: 960),
              "width: Ariadne keeps its own width within its limits, by the rule every drawer shares")
        do {
            // The spider (Jason, Dec 11: the spider alone, no strand): the brand kit's shapes unchanged.
            // Rebuilt around them, the kit's logo/svg/silkwire-mark-mono-white.svg comes back byte for byte.
            let kitFile = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"-6 -6 210.6 220\" width=\"210.6\" height=\"220\" role=\"img\" aria-label=\"Silkwire\">\n<title>Silkwire</title>\n"
                + AriadneSpiderArt.kitShapes + "\n</svg>\n"
            let kitHash = SHA256.hash(data: Data(kitFile.utf8)).map { String(format: "%02x", $0) }.joined()
            check(kitHash == "93890fbc25c253b8ffaefa4384d78c3d3abaf7f5d8457d39aab8c50620751c38",
                  "spider: the kit's shapes are unchanged (the kit file rebuilt from them hashes \(kitHash.prefix(12))…)")
            // Nothing in Ariadne draws the old thread any more, wherever the mark is shown.
            let drawing = ["AriadneView.swift", "Ariadne.swift"].compactMap { try? String(contentsOfFile: "Sources/Silkwire/" + $0, encoding: .utf8) }
            check(drawing.count == 2 && drawing.allSatisfy { !$0.contains("AriadneSpiderMark") && !$0.contains("static let thread") && !$0.contains("<rect") },
                  "spider: no mark in Ariadne hangs from a thread")
            check(drawing.first.map { $0.contains("AriadneSpider(height: Ariadne.startMarkHeight)") && !$0.contains("AriadneWebMark") && !$0.contains("AriadneMark(") } == true && Ariadne.startMarkHeight == 38,
                  "spider: the start page shows the same spider, as tall as the web was (38 pt), and the web is gone")
        }
        do {
            // The rail's spider (Jason, Dec 6: drop the thread): the same kit shapes, no thread, cropped
            // to exactly the spider. Its box is the shapes' own extreme points, worked out here from them.
            let rail = AriadneSpiderArt.railSVG
            check(rail.contains(AriadneSpiderArt.kitShapes) && !rail.contains("<rect") && rail.components(separatedBy: "<path").count == AriadneSpiderArt.kitShapes.components(separatedBy: "<path").count,
                  "rail spider: the kit's shapes, unchanged and nothing added (no thread)")
            var xs: [Double] = [], ys: [Double] = []
            for piece in AriadneSpiderArt.kitShapes.components(separatedBy: " d=\"").dropFirst() {
                let path = piece.prefix { $0 != "\"" }
                let numbers = path.split(whereSeparator: { !"0123456789.-".contains($0) }).compactMap { Double($0) }
                for i in stride(from: 0, to: numbers.count - 1, by: 2) { xs.append(numbers[i]); ys.append(numbers[i + 1]) }
            }
            let box = AriadneSpiderArt.railViewBox
            let measured = (x: xs.min() ?? 0, y: ys.min() ?? 0, width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0))
            check(abs(box.x - measured.x) < 0.001 && abs(box.y - measured.y) < 0.001 && abs(box.width - measured.width) < 0.001 && abs(box.height - measured.height) < 0.001
                  && rail.contains("viewBox=\"41.4 45.3 157.2 150.8\""),
                  "rail spider: cropped to the shapes' own extremes, \(measured.x) \(measured.y) \(measured.width) × \(measured.height)")
            check(abs(AriadneRailIcon.spiderWidth / AriadneRailIcon.spiderHeight - measured.width / measured.height) < 0.0001 && AriadneRailIcon.spiderHeight == 18 && AriadneRailIcon.size == 22,
                  "rail spider: drawn 18 pt tall at the kit's own proportions (\(String(format: "%.2f", AriadneRailIcon.spiderWidth)) wide), in the button's unchanged 22 pt icon box")
            if let image = AriadneSpiderArt.railImage,
               let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1572, pixelsHigh: 1508, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                          isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
               let context = NSGraphicsContext(bitmapImageRep: rep) {
                check(image.isTemplate, "rail spider: a template image, so it takes the rail's tint")
                // Ten pixels per unit: pixel (x, y) from the top-left is the unit (41.4 + x/10, 45.3 + y/10).
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
                image.draw(in: NSRect(x: 0, y: 0, width: 1572, height: 1508)); context.flushGraphics()
                NSGraphicsContext.restoreGraphicsState()
                func alpha(_ ux: Double, _ uy: Double) -> CGFloat { rep.colorAt(x: Int((ux - 41.4) * 10), y: Int((uy - 45.3) * 10))?.alphaComponent ?? 0 }
                // Where the thread hung (x 118.5–121.5, from the top down into the head at y 104.5), nothing.
                check(stride(from: 46.0, through: 103.5, by: 0.5).allSatisfy { y in [118.6, 120, 121.4].allSatisfy { alpha($0, y) < 0.05 } },
                      "rail spider: no thread above the head (x 118.5–121.5, y 46–103.5 is empty)")
                // The legs that reach the crop's top-right and bottom-left corners, where each is ~1.3 units wide.
                check(alpha(120, 115) > 0.9 && alpha(120, 147) > 0.9 && alpha(182.5, 55) > 0.9 && alpha(58.5, 185) > 0.9,
                      "rail spider: the head, the body and the legs that reach the crop's corners are drawn")
            } else { check(false, "rail spider: the artwork decodes (this macOS reads SVG)") }
        }

        // MARK: 2b. The loading cover: the theme over a page until it paints
        do {
            func settle(_ seconds: Double) { let end = Date().addingTimeInterval(seconds); while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
            final class Owner {}
            let owner = Owner(), otherOwner = Owner()
            var heard: [Bool] = [], otherHeard: [Bool] = []
            let cover = AriadneLoadingCover()
            cover.watch(owner) { heard.append($0) }
            cover.watch(otherOwner) { otherHeard.append($0) }
            check(cover.covering && !cover.committed, "cover: a new page starts covered")
            cover.pageColourChanged(); cover.firstContentfulPaint(); cover.loadFinished(); settle(0.7)
            check(cover.covering && heard.isEmpty, "cover: nothing before the first commit lifts it (WebKit's empty first document isn't the page)")
            cover.pageCommitted()
            check(cover.covering, "cover: the commit alone doesn't lift it (the page hasn't painted)")
            cover.pageColourChanged()
            check(!cover.covering && heard == [false] && otherHeard == [false] && cover.liftedBy == "page colour",
                  "cover: the page's own colour landing lifts it at once, and every drawer showing the page hears it")
            cover.restart()
            check(cover.covering && !cover.committed && heard == [false, true] && cover.liftedBy == nil, "cover: a stopped web process covers the page again until its next page paints")
            cover.pageCommitted(); cover.firstContentfulPaint()
            check(cover.covering, "cover: the first contentful paint waits \(AriadneLoadingCover.afterFirstContentfulPaint) s (it's reported just before the pixels)")
            settle(AriadneLoadingCover.afterFirstContentfulPaint + 0.15)
            check(!cover.covering && cover.liftedBy == "first contentful paint", "cover: then the first contentful paint lifts it")
            cover.restart(); cover.pageCommitted(); cover.loadFinished()
            settle(0.05); cover.firstContentfulPaint()
            settle(AriadneLoadingCover.afterFirstContentfulPaint + 0.15)
            check(!cover.covering && cover.liftedBy == "first contentful paint",
                  "cover: a load that finished first doesn't hold the cover for its \(AriadneLoadingCover.afterFinish) s: the paint just after lifts it sooner")
            cover.restart(); cover.pageCommitted(); cover.loadFinished()
            settle(AriadneLoadingCover.afterFinish - 0.2)
            check(cover.covering, "cover: with no paint reported, a finished load keeps it on for \(AriadneLoadingCover.afterFinish) s")
            settle(0.4)
            check(!cover.covering && cover.liftedBy == "load finished", "cover: and then lifts it (a page with nothing contentful)")
            cover.restart(); cover.pageCommitted(); cover.firstContentfulPaint(); cover.restart(); settle(AriadneLoadingCover.afterFirstContentfulPaint + 0.15)
            check(cover.covering, "cover: a lift still waiting when the web process stops is dropped")
            cover.unwatch(otherOwner); let before = otherHeard.count
            cover.pageCommitted(); cover.pageColourChanged()
            check(otherHeard.count == before && heard.last == false, "cover: a drawer that stopped watching hears nothing more")
            check(StandInPage().loadingCover == nil, "cover: a page without one (the test's stand-in) is never covered")
        }

        // MARK: 3. The browser with a stand-in page
        let modelDefaults = IsolatedDefaults.make()
        let browser = AriadneBrowser(defaults: modelDefaults)
        browser.openOutside = { openedOutside.append($0) }
        browser.drawerOpened()
        check(browser.page == nil && browser.addressRequest == 1, "browser: opened with no last page, nothing loads and the keyboard goes to the address bar")
        check(browser.go("example.com") && standIns.count == 1 && standIns[0].calls == ["load https://example.com"], "browser: Return on a site name loads it over https")
        check(browser.state.url?.absoluteString == "https://example.com" && browser.state.secure && browser.lastPage?.absoluteString == "https://example.com",
              "browser: the toolbar follows the page, and the page is remembered")
        check(!browser.go("mailto:someone@example.com") && browser.notice?.action == .openOtherApp(url("mailto:someone@example.com")) && openedOutside.isEmpty,
              "browser: a mail link waits for Open; nothing opens on its own")
        browser.perform(browser.notice!.action)
        check(openedOutside == [url("mailto:someone@example.com")] && browser.notice == nil, "browser: Open hands the link to its app, and the notice goes")
        check(!browser.go("file:///etc/hosts") && browser.notice?.text == Ariadne.refusedNotWeb && standIns[0].calls.count == 1, "browser: a local file is refused and nothing loads")
        _ = browser.go("second.example")
        check(browser.state.canGoBack && !browser.state.canGoForward && browser.notice == nil, "browser: a second page can go Back; opening it cleared the refusal")
        browser.back()
        check(browser.state.url?.host == "example.com" && browser.state.canGoForward, "browser: Back returns to the first page, Forward is ready")
        browser.forward()
        check(browser.state.url?.host == "second.example", "browser: Forward goes to the second page again")
        browser.pageNotice(AriadneNotice(text: "Saved report.pdf.", action: .showFile(URL(fileURLWithPath: "/nonexistent/report.pdf")), clearsOnNavigation: false))
        _ = browser.go("third.example")
        check(browser.notice?.text == "Saved report.pdf.", "browser: a finished download's notice stays when another page opens")
        browser.pageNotice(AriadneNotice(text: "Couldn't open the page.", action: .retry(url("https://third.example"))))
        browser.pageCommitted()
        check(browser.notice == nil, "browser: a failure's notice goes when the next page shows")
        browser.openInBrowser()
        check(openedOutside.last == url("https://third.example"), "browser: Open in Your Browser hands over the page's own address")
        browser.drawerClosed()
        check(standIns[0].calls.last == "pause" && browser.page === standIns[0], "browser: closing the drawer stops sound and video and keeps the page")
        let relaunched = AriadneBrowser(defaults: modelDefaults)
        relaunched.drawerOpened()
        check(standIns.count == 2 && standIns[1].calls == ["load https://third.example"], "browser: after a relaunch, the last page opens again")
        modelDefaults.set("file:///etc/hosts", forKey: Ariadne.lastPageKey)
        check(AriadneBrowser(defaults: modelDefaults).lastPage == nil, "browser: a remembered address that isn't a web page is never reopened")
        modelDefaults.set("https://third.example", forKey: Ariadne.lastPageKey)
        let clearing = Task { @MainActor in await relaunched.clearEverything() }
        _ = clearing
        let until = Date().addingTimeInterval(2)
        while relaunched.page != nil || clearedData == 0, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        check(clearedData == 1 && relaunched.page == nil && relaunched.state == AriadnePageState() && modelDefaults.string(forKey: Ariadne.lastPageKey) == nil
              && relaunched.notice?.text.contains("Safari isn't affected") == true,
              "browser: Clear Website Data clears the store, the page, its history and the last page")

        // MARK: 3b. Folder preview (Ariadne 2): the rules on real folders, then the browser
        let folderFixtures = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("AriadneFolders-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folderFixtures) }
        let folderSite = folderFixtures.appendingPathComponent("site", isDirectory: true)
        let folderOutside = folderFixtures.appendingPathComponent("outside", isDirectory: true)
        let folderBare = folderFixtures.appendingPathComponent("no-index", isDirectory: true)
        let folderSecond = folderFixtures.appendingPathComponent("second site", isDirectory: true)
        do {
            let fm = FileManager.default
            for dir in [folderSite.appendingPathComponent("lib"), folderSite.appendingPathComponent("sub"), folderSite.appendingPathComponent("empty-sub"),
                        folderSite.appendingPathComponent("%2e%2e"), folderOutside, folderBare, folderSecond] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            func put(_ file: URL, _ text: String) throws { try Data(text.utf8).write(to: file) }
            try put(folderSite.appendingPathComponent("index.html"), "<title>home</title>")
            try put(folderSite.appendingPathComponent("lib/a.js"), "export const a = 1;")
            try put(folderSite.appendingPathComponent("lib/swap.js"), "export const swap = 1;")
            try put(folderSite.appendingPathComponent("sub/index.html"), "<title>sub</title>")
            try put(folderSite.appendingPathComponent(".env"), "SECRET=never-served")
            try put(folderSite.appendingPathComponent("%2e%2e/x.txt"), "a folder literally named %2e%2e, inside")
            try put(folderOutside.appendingPathComponent("secret.txt"), "CANARY-OUTSIDE")
            try put(folderBare.appendingPathComponent("readme.txt"), "no index here")
            try put(folderSecond.appendingPathComponent("index.html"), "<title>second</title>")
            try fm.createSymbolicLink(atPath: folderSite.appendingPathComponent("link-file").path, withDestinationPath: "../outside/secret.txt")
            try fm.createSymbolicLink(atPath: folderSite.appendingPathComponent("link-dir").path, withDestinationPath: folderOutside.path)
            try fm.createSymbolicLink(atPath: folderSite.appendingPathComponent("inner-link.js").path, withDestinationPath: "lib/a.js")
        }
        guard let folderRoot = AriadneFolder.realPath(folderSite.path) else { throw nativeFailure("fixture folder has no real path") }
        func look(_ encodedPath: String) -> AriadneFolder.Lookup { AriadneFolder.lookup(percentEncodedPath: encodedPath, root: folderRoot) }
        func inside(_ relative: String) -> AriadneFolder.Lookup { .file(folderRoot + "/" + relative) }
        let outside = AriadneFolder.Lookup.refused(AriadneFolder.refusedOutside)
        check(look("/") == inside("index.html") && look("") == inside("index.html"), "folder: its own address serves its index.html")
        check(AriadneFolder.lookup(URL(string: "ariadne-folder://x/lib/a.js?v=2#top")!, root: folderRoot) == inside("lib/a.js"),
              "folder: a cache-busting ?v=2 and a #fragment still find the file")
        check(look("/sub/") == inside("sub/index.html") && look("/sub") == .addSlash("/sub/"), "folder: a folder inside serves its index.html; without its closing / it's sent there")
        check(look("/empty-sub/") == .notFound && look("/nope.js") == .notFound, "folder: nothing there is a plain not-found")
        check(AriadneFolder.lookup(percentEncodedPath: "/", root: AriadneFolder.realPath(folderBare.path)!) == .missingIndex, "folder: a folder with no index.html says so")
        let traversal: [(String, String)] = [
            ("/../outside/secret.txt", "../"), ("/%2e%2e/outside/secret.txt", "%2e%2e"), ("/%2E%2E/outside/secret.txt", "%2E%2E"),
            ("/lib/%2e%2e/%2e%2e/outside/secret.txt", "lib/%2e%2e/%2e%2e"), ("/..%2Foutside%2Fsecret.txt", "..%2F"),
            ("//etc/hosts", "an absolute path (//etc/hosts)"), ("/%2Fetc%2Fhosts", "an encoded absolute path (%2Fetc%2Fhosts)"),
            ("/link-file", "a symlink to a file outside"), ("/link-dir/secret.txt", "a file through a symlink to a folder outside"), ("/link-dir/", "a symlink to a folder outside")]
        for (path, what) in traversal { check(look(path) == outside, "folder: \(what) is refused (\(look(path)))") }
        check(look("/%252e%252e/x.txt") == inside("%2e%2e/x.txt") && look("/%252e%252e/outside/secret.txt") == .notFound,
              "folder: double-encoded %252e%252e is decoded once, to the name %2e%2e inside the folder, never to ..")
        check(look("/.env") == .refused(AriadneFolder.refusedHidden) && look("/%2Eenv") == .refused(AriadneFolder.refusedHidden), "folder: hidden files (.env) aren't served")
        check(look("/a%00b") == .refused(AriadneFolder.refusedUnreadable) && look("/%zz") == .refused(AriadneFolder.refusedUnreadable), "folder: a NUL or a broken %-escape is refused")
        check(look("/inner-link.js") == inside("lib/a.js"), "folder: a symlink that stays inside the folder works")
        let aliasFile = folderSite.appendingPathComponent("alias-to-secret")
        if let aliasData = try? folderOutside.appendingPathComponent("secret.txt").bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil),
           (try? URL.writeBookmarkData(aliasData, to: aliasFile)) != nil {
            check(look("/alias-to-secret") == outside, "folder: a Finder alias to a file outside is refused")
        } else { print("    INFO a Finder alias couldn't be made in this sandbox; the alias check runs in the WebKit folder suite") }
        if case .file(let real) = look("/lib/a.js"), let fd = AriadneFolder.openFile(real, root: folderRoot) {
            var bytes = [UInt8](repeating: 0, count: 64); let count = read(fd, &bytes, 64); close(fd)
            check(String(decoding: bytes.prefix(max(0, count)), as: UTF8.self) == "export const a = 1;", "folder: a file found is opened and read")
        } else { check(false, "folder: a file found is opened and read") }
        if case .file(let real) = look("/lib/swap.js") {
            // Swapped for a link to the outside after the check and before the read.
            try FileManager.default.removeItem(atPath: real)
            try FileManager.default.createSymbolicLink(atPath: real, withDestinationPath: folderOutside.appendingPathComponent("secret.txt").path)
            check(AriadneFolder.openFile(real, root: folderRoot) == nil, "folder: a file swapped for a link to the outside between check and read isn't opened")
        } else { check(false, "folder: a file swapped for a link to the outside between check and read isn't opened") }
        check(AriadneFolder.openFile(AriadneFolder.realPath(folderOutside.appendingPathComponent("secret.txt").path)!, root: folderRoot) == nil, "folder: a file outside is never opened")

        // Round 2 (Codex): a hidden file is refused by where the address really leads, not only by its
        // name. Every name below the folder counts; the folder itself and its parents don't.
        do {
            let fm = FileManager.default
            func put(_ file: URL, _ text: String) throws { try Data(text.utf8).write(to: file) }
            for dir in [".git", "sub/.secret", "pub", "swapdir", "x\u{600}"] {
                try fm.createDirectory(at: folderSite.appendingPathComponent(dir), withIntermediateDirectories: true)
            }
            try put(folderSite.appendingPathComponent(".git/HEAD"), "ref: refs/heads/main")
            try put(folderSite.appendingPathComponent(".git/config"), "[remote] url = never-served")
            try put(folderSite.appendingPathComponent(".git/config.js"), "export const secret = 1;")
            try put(folderSite.appendingPathComponent("sub/.secret/file.txt"), "never-served")
            try put(folderSite.appendingPathComponent("swapdir/config.js"), "export const plain = 1;")
            try put(folderSite.appendingPathComponent("x\u{600}/.env"), "SECRET=never-served")
            try fm.createSymbolicLink(atPath: folderSite.appendingPathComponent("config.js").path, withDestinationPath: ".env")
            try fm.createSymbolicLink(atPath: folderSite.appendingPathComponent("git-head.txt").path, withDestinationPath: ".git/HEAD")
            try fm.createSymbolicLink(atPath: folderSite.appendingPathComponent("repo").path, withDestinationPath: ".git")
            try fm.createSymbolicLink(atPath: folderSite.appendingPathComponent("notes.txt").path, withDestinationPath: "sub/.secret/file.txt")
            try fm.createSymbolicLink(atPath: folderSite.appendingPathComponent("sub/shown").path, withDestinationPath: ".secret")
            try fm.createSymbolicLink(atPath: folderSite.appendingPathComponent("pub/index.html").path, withDestinationPath: "../.env")
        }
        let hidden = AriadneFolder.Lookup.refused(AriadneFolder.refusedHidden)
        let leadsHidden: [(String, String)] = [
            ("/config.js", "a link named config.js that leads to .env"), ("/git-head.txt", "a link into .git/"),
            ("/repo/config", "a file through a link to the .git folder"), ("/repo/", "a link to the .git folder, as a folder"),
            ("/repo", "a link to the .git folder, without its closing /"), ("/notes.txt", "a link to sub/.secret/file.txt"),
            ("/sub/shown/file.txt", "a file through a link to sub/.secret"), ("/pub/", "a folder whose index.html is a link to .env"),
            ("/sub/.secret/file.txt", "sub/.secret/file.txt by its own name"),
            ("/x%D8%80/.env", "a .env after a slash that Swift joins to the character before it (U+0600)"),
            ("/x%D8%80/.not-there", "a hidden name that isn't there, after that joined slash (the address check alone)")]
        for (path, what) in leadsHidden { check(look(path) == hidden, "folder: \(what) is refused as hidden (\(look(path)))") }
        let aliasInside = folderSite.appendingPathComponent("alias-to-a")
        if let aliasData = try? folderSite.appendingPathComponent("lib/a.js").bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil),
           (try? URL.writeBookmarkData(aliasData, to: aliasInside)) != nil {
            check(look("/alias-to-a") == outside, "folder: a Finder alias to a normal file in the folder is still refused, never followed")
        } else { print("    INFO a Finder alias couldn't be made in this sandbox; the alias check runs in the WebKit folder suite") }
        if case .file(let real) = look("/swapdir/config.js") {
            // The folder holding the file is swapped for a link to .git after the check and before the read.
            try FileManager.default.removeItem(at: folderSite.appendingPathComponent("swapdir"))
            try FileManager.default.createSymbolicLink(atPath: folderSite.appendingPathComponent("swapdir").path, withDestinationPath: ".git")
            let plain = open(real, O_RDONLY | O_NOFOLLOW)
            var named = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let swapped = plain >= 0 && fcntl(plain, F_GETPATH, &named) != -1 && String(cString: named).hasSuffix("/.git/config.js")
            if plain >= 0 { close(plain) }
            check(swapped && AriadneFolder.openFile(real, root: folderRoot) == nil,
                  "folder: a folder swapped for a link to .git between check and read: the same path now opens .git/config.js (\(swapped)), and Ariadne opens nothing")
        } else { check(false, "folder: a folder swapped for a link to .git between check and read: Ariadne opens nothing") }
        check(!AriadneFolder.hasHiddenName("/p/.worktrees/y", below: "/p/.worktrees/y") && !AriadneFolder.hasHiddenName("/p/.worktrees/y/lib/m.js", below: "/p/.worktrees/y")
              && AriadneFolder.hasHiddenName("/p/.worktrees/y/sub/.git/HEAD", below: "/p/.worktrees/y") && AriadneFolder.hasHiddenName("/p/.worktrees/yz/a.js", below: "/p/.worktrees/y")
              && AriadneFolder.hasHiddenName("/x/.env", below: "/") && !AriadneFolder.hasHiddenName("/x/a.js", below: "/"),
              "folder: only names below the folder count as hidden; the folder and its parents may be hidden; a path not inside the folder counts as hidden")
        let underHidden = folderFixtures.appendingPathComponent("Projects/x/.worktrees/y", isDirectory: true)
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: underHidden.appendingPathComponent("lib"), withIntermediateDirectories: true)
            try Data("<title>y</title>".utf8).write(to: underHidden.appendingPathComponent("index.html"))
            try Data("export const m = 1;".utf8).write(to: underHidden.appendingPathComponent("lib/m.js"))
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: underHidden.appendingPathComponent("tex.png"))
            try Data("SECRET=never-served".utf8).write(to: underHidden.appendingPathComponent(".env"))
            try fm.createSymbolicLink(atPath: underHidden.appendingPathComponent("config.js").path, withDestinationPath: ".env")
        }
        if let yRoot = AriadneFolder.realPath(underHidden.path) {
            let yLook: (String) -> AriadneFolder.Lookup = { AriadneFolder.lookup(percentEncodedPath: $0, root: yRoot) }
            let opened = ["/", "/lib/m.js", "/tex.png"].filter { path in
                guard case .file(let real) = yLook(path), let fd = AriadneFolder.openFile(real, root: yRoot) else { return false }
                close(fd); return true
            }
            check(yRoot.contains("/.worktrees/") && opened.count == 3, "folder: a folder chosen inside a hidden parent (.worktrees) opens: its index.html, a module, a texture (\(opened))")
            check(yLook("/config.js") == hidden && yLook("/.env") == hidden, "folder: inside a hidden parent, a link to the folder's own .env is still refused")
        } else { check(false, "folder: a folder chosen inside a hidden parent (.worktrees) opens") }
        let types: [(String, String)] = [("js", "text/javascript"), ("mjs", "text/javascript"), ("json", "application/json"), ("glb", "model/gltf-binary"),
                                         ("gltf", "model/gltf+json"), ("png", "image/png"), ("jpg", "image/jpeg"), ("wasm", "application/wasm"),
                                         ("html", "text/html"), ("css", "text/css"), ("svg", "image/svg+xml"), ("ktx2", "image/ktx2"), ("zzz", "application/octet-stream")]
        let wrongTypes = types.filter { !AriadneFolder.mimeType(forExtension: $0.0).hasPrefix($0.1) }
        check(wrongTypes.isEmpty, "folder: each kind of file gets the type browsers expect, JavaScript as text/javascript (wrong: \(wrongTypes))")
        check(Ariadne.route(url("ariadne-folder://x/"), mainFrame: true) == .refuse && Ariadne.route(url("ariadne-folder://x/a.js"), mainFrame: false) == .refuse
              && Ariadne.resolve("ariadne-folder://x/") == .refused(Ariadne.refusedFolderAddress) && Ariadne.resolve("file:///etc/hosts") == .refused(Ariadne.refusedNotWeb),
              "folder: web pages and the address bar can't reach a folder's address; file:// is still refused")
        check(Ariadne.resolve("file:///Users/someone/My Project/index.html") == .refused(Ariadne.refusedNotWeb)
              && Ariadne.resolve("ariadne-folder://x/a b.html") == .refused(Ariadne.refusedFolderAddress)
              && Ariadne.resolve("/Users/someone/My Project/index.html") == .refused(Ariadne.refusedLocalPath)
              && Ariadne.resolve("/tmp/site") == .refused(Ariadne.refusedLocalPath) && Ariadne.resolve("~/Projects/site") == .refused(Ariadne.refusedLocalPath)
              && Ariadne.resolve("what is file: in a url") == .search(Ariadne.searchURL("what is file: in a url")),
              "folder: a file's address or a path with spaces in it is refused, never sent to the search engine; other words with a colon are still a search")

        // The browser, with stand-in pages and a stand-in for macOS's folder access that records
        // each bookmark made, each access opened and each access given back.
        var folderStandIns: [StandInPage] = []
        AriadneBrowser.testFolderPageFactory = { _ in let page = StandInPage(); folderStandIns.append(page); return page }
        var accessLog: [String] = []
        var unreachable: Set<String> = []
        AriadneBrowser.testFolderAccess = AriadneFolderAccess(
            bookmark: { folder in accessLog.append("bookmark " + folder.lastPathComponent); return Data(("bookmark:" + folder.path).utf8) },
            open: { data in
                let path = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "bookmark:", with: "")
                let name = (path as NSString).lastPathComponent
                if unreachable.contains(path) { accessLog.append("unreachable " + name); throw nativeFailure("the folder can't be reached") }
                accessLog.append("open " + name)
                return (URL(fileURLWithPath: path, isDirectory: true), false, { accessLog.append("give back " + name) })
            })
        let folderDefaults = IsolatedDefaults.make()
        let fb = AriadneBrowser(defaults: folderDefaults)
        var fbOutside: [URL] = []
        fb.openOutside = { fbOutside.append($0) }
        fb.drawerOpened()
        _ = fb.go("example.com")
        let webPage = fb.page as? StandInPage
        fb.openFolder(folderSite)
        let firstSession = fb.folder
        check(accessLog == ["bookmark site", "open site"] && firstSession?.name == "site" && folderStandIns.count == 1
              && folderStandIns[0].calls == ["load ariadne-folder://\(firstSession?.host ?? "?")/"],
              "folder mode: Open Folder makes a bookmark, opens its access and loads the folder's own address in a page of its own (\(accessLog))")
        check(fb.shownPage === folderStandIns[0] && webPage?.calls.last == "pause" && fb.page === webPage,
              "folder mode: the drawer shows the folder's page; the web page waits behind it, paused")
        check(fb.display(fb.state.url) == "site/" && folderDefaults.data(forKey: AriadneFolder.bookmarkKey) != nil,
              "folder mode: the bar reads “site/”, and the folder is remembered by its bookmark only")
        webPage?.load(url("https://background.example"))
        check(fb.state.url?.host == firstSession?.host, "folder mode: the web page behind can't change what the toolbar shows")
        check(fb.go("site/sub/") && folderStandIns[0].calls.last == "load ariadne-folder://\(firstSession?.host ?? "?")/sub/" && fb.folder === firstSession,
              "folder mode: typing “site/sub/” opens that path in the folder")
        check(fb.folderAddress("site/a b.html", in: firstSession!)?.absoluteString == "ariadne-folder://\(firstSession!.host)/a%20b.html"
              && fb.folderAddress("elsewhere/x.html", in: firstSession!) == nil, "folder mode: a path with a space is encoded; another name isn't the folder")
        let withQuery = URL(string: "ariadne-folder://\(firstSession!.host)/a%20b/?v=2&q=a%26b")!
        check(AriadneFolder.display(withQuery, folderName: "site") == "site/a b/?v=2&q=a%26b"
              && fb.folderAddress("site/a b/?v=2&q=a%26b", in: firstSession!) == withQuery,
              "folder mode: the bar shows a query (?v=2) as it is, and typing what it shows opens the same address")
        fb.reload()
        check(folderStandIns[0].calls.last == "reload" && webPage?.calls.last != "reload", "folder mode: Reload reloads the folder's page")
        fb.openFolder(folderSecond)
        check(accessLog.suffix(3) == ["bookmark second site", "give back site", "open second site"] && firstSession?.closed == true
              && fb.folder?.host != firstSession?.host && folderStandIns.count == 2 && folderStandIns[0].calls.contains("stop") && folderStandIns[0].events == nil,
              "folder mode: opening another folder gives the first one's access back and gives the new one a new address (\(accessLog.suffix(3)))")
        let relaunchedFolder = AriadneBrowser(defaults: folderDefaults)
        let webPagesBefore = standIns.count
        relaunchedFolder.drawerOpened()
        check(relaunchedFolder.folder?.name == "second site" && accessLog.last == "open second site" && standIns.count == webPagesBefore,
              "folder mode: after a relaunch the open folder comes back through its bookmark, and no web page loads")
        check(relaunchedFolder.go("example.org") && relaunchedFolder.folder == nil && accessLog.last == "give back second site"
              && folderDefaults.data(forKey: AriadneFolder.bookmarkKey) == nil && relaunchedFolder.page != nil,
              "folder mode: going to a web page closes the folder, gives its access back and forgets its bookmark")
        fb.openFolder(folderSite)
        fb.closeFolder()
        check(fb.folder == nil && accessLog.last == "give back site" && fb.shownPage === webPage && fb.state.url?.host == "background.example"
              && folderDefaults.data(forKey: AriadneFolder.bookmarkKey) == nil,
              "folder mode: Close Folder gives the access back and brings the web page back where it was")
        let lostDefaults = IsolatedDefaults.make()
        lostDefaults.set(Data(("bookmark:" + folderSite.path).utf8), forKey: AriadneFolder.bookmarkKey)
        lostDefaults.set("site", forKey: AriadneFolder.nameKey)
        unreachable.insert(folderSite.path)
        let lostBrowser = AriadneBrowser(defaults: lostDefaults)
        let opensBefore = accessLog.filter { $0.hasPrefix("open ") }.count
        lostBrowser.drawerOpened()
        check(lostBrowser.folder == nil && lostBrowser.notice?.action == .pickFolder && lostBrowser.notice?.text.contains("Pick it again") == true
              && lostDefaults.data(forKey: AriadneFolder.bookmarkKey) == nil && accessLog.filter { $0.hasPrefix("open ") }.count == opensBefore,
              "folder mode: when the folder can't be reached Jason is asked to pick it again, and nothing else is opened")
        unreachable.removeAll()
        lostBrowser.pickFolder = { _, start in start == nil ? folderSite : nil }
        lostBrowser.perform(.pickFolder)
        let pickUntil = Date().addingTimeInterval(3)
        while lostBrowser.folder == nil, Date() < pickUntil { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        check(lostBrowser.folder?.name == "site" && lostBrowser.notice == nil, "folder mode: Choose Folder… opens the folder Jason picks again")
        lostBrowser.closeFolder()
        var releasedGone = false
        check(AriadneFolderSession(folder: folderFixtures.appendingPathComponent("gone"), release: { releasedGone = true }) == nil && releasedGone,
              "folder mode: a folder that isn't there isn't served, and its access is given back at once")
        check(fbOutside.isEmpty, "folder mode: nothing was handed outside")

        // MARK: 4. The real window, offscreen
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("Ariadne-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        // Pictures go to SILKWIRE_ARIADNE_SHOTS, or (in the sealed launcher, which passes no other
        // variables) to the checkout's output/ariadne-shots, the one place outside the run it may write.
        let environment = ProcessInfo.processInfo.environment
        let shots = (environment["SILKWIRE_ARIADNE_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/ariadne-shots" }).map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }

        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        func room(_ title: String, agent: String?, lead: String) -> Conversation {
            var room = Conversation(); room.projectID = project.id; room.title = title
            if let agent { room.focusedAgent = agent; room.recipient = agent; room.roomMembers = [agent] }
            let authors = ["Jason", agent.map { $0.capitalized } ?? "Claude"]
            for index in 0..<12 {
                let author = authors[index % 2]
                room.messages.append(Message(author: author, text: "\(lead) message \(index + 1). Enough words here to wrap onto a second line in a room this wide.",
                                             state: author == "Jason" ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(index - 300) * 60)))
            }
            return room
        }
        let team = room("Collaboration", agent: nil, lead: "Team room")
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in AriadneFixtureTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        let futureBody = try FutureMarkdown.encode(FuturePage(preamble: "# Future\n\n## North Stars\n\n- One window where the whole team works\n",
                                                               items: [FutureItem(title: "A browser in a drawer", details: "Ariadne opens beside the rail.")]))
        store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: "Future", body: futureBody, baseRevision: nil)
        WorkbenchPresenter.shared.refresh(store)

        let defaults = SilkwireDefaults.store
        let widthKeys = [Ariadne.widthKey, WorkbenchLayout.widthKey, PanelWidths.futureKey, PanelWidths.alexandriaLibraryKey, PanelWidths.alexandriaPageKey]
        for key in widthKeys + [Ariadne.lastPageKey] { defaults.removeObject(forKey: key) }
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AgentTestWorkbench.recording = true

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is AriadneTestWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func settle(_ host: NSView) { for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) } }
        func bitmap(_ host: NSView) -> NSBitmapImageRep? {
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        func save(_ rep: NSBitmapImageRep?, _ name: String) {
            guard let shots, let png = rep?.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: shots.appendingPathComponent(name + ".png"))
        }
        /// The top of Ariadne's drawer (its title bar), cut from a picture of the whole window.
        func saveTitleBar(_ rep: NSBitmapImageRep?, host: NSView, _ name: String) {
            guard let rep, let frame = AgentTestWorkbench.drawerFrames["ariadne"], let image = rep.cgImage else { return }
            let scale = CGFloat(rep.pixelsWide) / host.bounds.width
            guard let cut = image.cropping(to: CGRect(x: frame.minX * scale, y: frame.minY * scale, width: min(frame.width, 480) * scale, height: 64 * scale).integral) else { return }
            save(NSBitmapImageRep(cgImage: cut), name)
        }
        func differing(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, in rect: CGRect, host: NSView) -> Int {
            let scale = CGFloat(a.pixelsWide) / host.bounds.width
            guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh, a.bytesPerRow == b.bytesPerRow,
                  a.bitsPerPixel == b.bitsPerPixel, let pa = a.bitmapData, let pb = b.bitmapData else { return Int.max }
            let bytes = a.bitsPerPixel / 8
            let x0 = max(0, Int(rect.minX * scale)), x1 = min(a.pixelsWide, Int(rect.maxX * scale))
            let y0 = max(0, Int(rect.minY * scale)), y1 = min(a.pixelsHigh, Int(rect.maxY * scale))
            guard x1 > x0, y1 > y0 else { return 0 }
            var count = 0
            for y in y0..<y1 {
                let row = y * a.bytesPerRow
                for x in x0..<x1 where memcmp(pa + row + x * bytes, pb + row + x * bytes, bytes) != 0 { count += 1 }
            }
            return count
        }
        func key(_ characters: String, ignoring: String? = nil, keyCode: UInt16, flags: NSEvent.ModifierFlags = [], in window: NSWindow) {
            window.makeKey()
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: characters,
                                                   charactersIgnoringModifiers: ignoring ?? characters, isARepeat: false, keyCode: keyCode) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.3)
        }
        func typeText(_ text: String, in window: NSWindow) {
            for character in text { key(String(character), keyCode: 0, in: window) }
        }
        func esc(_ window: NSWindow) { key("\u{1b}", keyCode: 53, in: window); pump(0.6) }
        func mount(width: CGFloat, height: CGFloat, dark: Bool = true) -> (AriadneTestWindow, NSHostingView<AnyView>, AlexandriaState, AriadneBrowser)? {
            AlexandriaState.initialDrawer = nil
            AgentTestWorkbench.drawerFrames = [:]
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, dark ? .dark : .light)))
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = AriadneTestWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = appearance
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            settle(host)
            guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0,
                  let library = AgentTestWorkbench.library, let browser = AriadneBrowser.lastMade else { return nil }
            browser.openOutside = { openedOutside.append($0) }
            return (window, host, library, browser)
        }
        func unmount(_ window: NSWindow) { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.3) }

        // The rail: the Ariadne button below Workbench, Staging only.
        func rail(_ enabled: Bool, dark: Bool = true, open: AlexandriaState.Drawer? = nil) -> (NSBitmapImageRep?, NSView) {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defaults.set((dark ? ThemeChoice.midnight : ThemeChoice.parchment).rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            defer { defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey); NSApplication.shared.appearance = NSAppearance(named: .darkAqua) }
            let state = AlexandriaState()
            if let open { state.setDrawer(open, open: true) }
            let host = NSHostingView(rootView: AnyView(AlexandriaRail(state: state, featuresEnabled: true, browserEnabled: enabled)
                .frame(width: WorkbenchLayout.railWidth, height: 360).background(SilkwireTheme.canvas).environment(\.colorScheme, dark ? .dark : .light)))
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: WorkbenchLayout.railWidth, height: 360)
            let window = AriadneTestWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.contentView = host; window.orderFront(nil)
            settle(host)
            let rep = bitmap(host)
            if open != nil { state.setDrawer(open!, open: false) }
            unmount(window)
            return (rep, host)
        }
        let (railOn, railHost) = rail(true), (railOff, _) = rail(false)
        save(railOn, "rail-staging")
        if let railOn, let railOff {
            // Alexandria 12–66, Future 72–126, Workbench 132–186, Ariadne 192–246 (top-left points).
            check(differing(railOn, railOff, in: CGRect(x: 0, y: 0, width: 66, height: 188), host: railHost) == 0, "rail: Alexandria, Future and Workbench draw the same with Ariadne added")
            check(differing(railOn, railOff, in: CGRect(x: 0, y: 190, width: 66, height: 58), host: railHost) > 200, "rail: the Ariadne button is drawn below Workbench")
            check(differing(railOn, railOff, in: CGRect(x: 0, y: 250, width: 66, height: 58), host: railHost) > 200, "rail: the Folio button is drawn below Ariadne")
        } else { check(false, "rail: pictures of the rail with and without Ariadne") }
        // The spider takes the rail's tint like the other marks: the strongest ink in its icon is
        // Workbench's ink, closed (secondary) and open (accent), in Midnight and in Parchment.
        func ink(_ rep: NSBitmapImageRep, top: CGFloat, height: CGFloat, scale: CGFloat) -> NSColor? {
            guard let background = rep.colorAt(x: Int(10 * scale), y: Int((top + 2) * scale))?.usingColorSpace(.sRGB) else { return nil }
            var best: (CGFloat, NSColor)?
            for y in Int(top * scale)..<Int((top + height) * scale) {
                for x in Int(18 * scale)..<Int(48 * scale) {
                    guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    let distance = abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent)
                        + abs(color.blueComponent - background.blueComponent)
                    if distance > (best?.0 ?? 0) { best = (distance, color) }
                }
            }
            return best?.1
        }
        func rgb(_ color: NSColor?) -> String {
            guard let color else { return "none" }
            return String(format: "%.2f,%.2f,%.2f", color.redComponent, color.greenComponent, color.blueComponent)
        }
        func same(_ a: NSColor?, _ b: NSColor?) -> Bool {
            guard let a, let b else { return false }
            return abs(a.redComponent - b.redComponent) < 0.05 && abs(a.greenComponent - b.greenComponent) < 0.05 && abs(a.blueComponent - b.blueComponent) < 0.05
        }
        for dark in [true, false] {
            let theme = dark ? "midnight" : "parchment"
            let (closed, closedHost) = rail(true, dark: dark), (ariadneOpen, _) = rail(true, dark: dark, open: .ariadne)
            let (workbenchOpen, _) = rail(true, dark: dark, open: .workbench)
            save(closed, "rail-\(theme)"); save(ariadneOpen, "rail-\(theme)-ariadne-open")
            guard let closed, let ariadneOpen, let workbenchOpen else { check(false, "rail pictures in \(theme)"); continue }
            let scale = CGFloat(closed.pixelsWide) / closedHost.bounds.width
            // Icon rows: Workbench's anvil 143–159, Ariadne's spider 202–220 in its 22 pt box 200–222 (top-left points).
            let workbenchInk = ink(closed, top: 143, height: 16, scale: scale), spiderInk = ink(closed, top: 199, height: 24, scale: scale)
            let workbenchOn = ink(workbenchOpen, top: 143, height: 16, scale: scale), spiderOn = ink(ariadneOpen, top: 199, height: 24, scale: scale)
            // The spider without its thread (Jason, Dec 6): as tall as Alexandria's columns and on the
            // same line. Both measured here from the drawn rail, in their own buttons (Alexandria 12–66,
            // Ariadne 192–246): a pixel is ink when it differs from the rail's colour on its row (at
            // x = 10) by more than 0.06 summed over R, G and B; icon and label split at the widest run
            // of empty rows. One pixel at this scale is \(1 / scale) pt.
            func inkBox(top: CGFloat) -> CGRect? {
                var rows: [(Int, Int, Int)] = []
                for y in Int(top * scale)..<Int((top + 54) * scale) {
                    guard let ground = closed.colorAt(x: Int(10 * scale), y: y)?.usingColorSpace(.sRGB) else { continue }
                    var lo = Int.max, hi = Int.min
                    for x in Int(6 * scale)..<Int(60 * scale) {
                        guard let c = closed.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if abs(c.redComponent - ground.redComponent) + abs(c.greenComponent - ground.greenComponent) + abs(c.blueComponent - ground.blueComponent) > 0.06 { lo = min(lo, x); hi = max(hi, x) }
                    }
                    if lo <= hi { rows.append((y, lo, hi)) }
                }
                guard rows.count > 1 else { return nil }
                var split = rows.count, widest = 0
                for i in 1..<rows.count where rows[i].0 - rows[i - 1].0 > widest { widest = rows[i].0 - rows[i - 1].0; split = i }
                let icon = rows[..<split]
                let minX = CGFloat(icon.map(\.1).min()!) / scale, maxX = CGFloat(icon.map(\.2).max()! + 1) / scale
                return CGRect(x: minX, y: CGFloat(icon.first!.0) / scale - top, width: maxX - minX, height: CGFloat(icon.last!.0 + 1 - icon.first!.0) / scale)
            }
            if let columns = inkBox(top: 12), let spider = inkBox(top: 192) {
                let line = String(format: "spider ink %.1f × %.1f pt, centre %.2f pt below its button's top; Alexandria %.1f × %.1f pt, centre %.2f",
                                  spider.width, spider.height, spider.midY, columns.width, columns.height, columns.midY)
                print("    rail, \(theme): " + line)
                check(abs(spider.height - columns.height) <= 0.5 + 0.01, "rail, \(theme): the spider is as tall as Alexandria's columns, to a pixel (\(line))")
                check(abs(spider.midY - columns.midY) <= 0.25 + 0.01, "rail, \(theme): the spider is centred on Alexandria's line, to half a pixel (\(line))")
                check(abs(spider.midX - WorkbenchLayout.railWidth / 2) <= 0.75, "rail, \(theme): the spider is centred on the rail (\(String(format: "%.2f", spider.midX)) of \(WorkbenchLayout.railWidth))")
                check(spider.minY > 8.5, "rail, \(theme): no thread above her: her ink starts \(String(format: "%.1f", spider.minY)) pt below the button's top (the thread started at 8.0)")
            } else { check(false, "rail, \(theme): the spider's and Alexandria's ink read") }
            // Its button keeps the reviewed 58 × 54 frame (the open wash shows it): only the mark changed.
            if let a = closed.bitmapData, let b = ariadneOpen.bitmapData, closed.bytesPerRow == ariadneOpen.bytesPerRow, closed.pixelsHigh == ariadneOpen.pixelsHigh {
                let bytes = closed.bitsPerPixel / 8
                var box: (Int, Int, Int, Int)? // minX, minY, maxX, maxY in pixels
                for y in 0..<closed.pixelsHigh {
                    for x in 0..<closed.pixelsWide where memcmp(a + y * closed.bytesPerRow + x * bytes, b + y * closed.bytesPerRow + x * bytes, bytes) != 0 {
                        box = box.map { (min($0.0, x), min($0.1, y), max($0.2, x), max($0.3, y)) } ?? (x, y, x, y)
                    }
                }
                let frame = box.map { CGRect(x: CGFloat($0.0) / scale, y: CGFloat($0.1) / scale, width: CGFloat($0.2 - $0.0 + 1) / scale, height: CGFloat($0.3 - $0.1 + 1) / scale) }
                check(frame.map { abs($0.minX - 4) <= 0.5 && abs($0.width - 58) <= 0.5 && abs($0.minY - 192) <= 0.5 && abs($0.height - 54) <= 0.5 } ?? false,
                      "rail, \(theme): Ariadne's button is still 58 × 54 at (4, 192) (open, it covers \(frame.map { "\($0)" } ?? "nothing"))")
            } else { check(false, "rail, \(theme): open and closed rail pictures compared") }
            check(same(workbenchInk, spiderInk), "rail, \(theme): the spider is Workbench's color while closed (spider \(rgb(spiderInk)), Workbench \(rgb(workbenchInk)))")
            check(same(workbenchOn, spiderOn) && !same(spiderOn, spiderInk),
                  "rail, \(theme): open, the spider takes the selected color as Workbench does (spider \(rgb(spiderOn)), Workbench \(rgb(workbenchOn)))")
            if let spiderInk, let canvas = closed.colorAt(x: Int(10 * scale), y: Int(203 * scale))?.usingColorSpace(.sRGB) {
                func light(_ c: NSColor) -> CGFloat { (c.redComponent + c.greenComponent + c.blueComponent) / 3 }
                check(dark ? light(spiderInk) > light(canvas) + 0.3 : light(spiderInk) < light(canvas) - 0.3,
                      "rail, \(theme): the spider is \(dark ? "light on Midnight" : "dark on Parchment") (spider \(rgb(spiderInk)) on the rail's \(rgb(canvas)))")
            } else { check(false, "rail, \(theme): the spider's ink and the rail's color read") }
        }
        // In the title bar it is the label's color: white on Midnight, black on Parchment, and it
        // follows any color it is given (a template image).
        for (dark, tint) in [(true, Color.primary), (false, Color.primary), (true, Color.red)] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let host = NSHostingView(rootView: AnyView(AriadneSpider(height: Ariadne.titleMarkHeight).foregroundStyle(tint).padding(4).environment(\.colorScheme, dark ? .dark : .light)))
            host.appearance = appearance; host.frame = NSRect(x: 0, y: 0, width: 24, height: 23)
            let window = AriadneTestWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.backgroundColor = .clear; window.isOpaque = false
            window.contentView = host; window.orderFront(nil); settle(host)
            var strongest: NSColor?
            if let rep = bitmap(host) {
                for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide {
                    if let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > (strongest?.alphaComponent ?? 0.5) { strongest = color }
                } }
            }
            unmount(window)
            let want: (CGFloat, CGFloat, CGFloat) = tint == .red ? (1, 0.23, 0.19) : dark ? (1, 1, 1) : (0, 0, 0)
            let near = strongest.map { abs($0.redComponent - want.0) < 0.2 && abs($0.greenComponent - want.1) < 0.2 && abs($0.blueComponent - want.2) < 0.2 } ?? false
            check(near, "title-bar mark, \(tint == .red ? "given red" : dark ? "Midnight" : "Parchment"): drawn \(tint == .red ? "red" : dark ? "white" : "black") (\(rgb(strongest)), alpha \(strongest.map { String(format: "%.2f", $0.alphaComponent) } ?? "none"))")
        }

        guard let (window, host, library, windowBrowser) = mount(width: 2300, height: 1100) else { throw nativeFailure("window not mounted") }
        let pagesBefore = standIns.count
        // ⌥⌘A, handed to the window's key equivalents (where a shortcut goes in the running app: a
        // posted Command key never reaches SwiftUI's shortcuts in an inactive app's offscreen window).
        if let shortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: "å", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0) {
            let handled = window.performKeyEquivalent(with: shortcut)
            settle(host)
            check(handled && library.drawer == .ariadne, "⌥⌘A opens Ariadne (handled by the window: \(handled))")
        } else { check(false, "⌥⌘A key event made") }
        if library.drawer != .ariadne { library.setDrawer(.ariadne, open: true); settle(host) }
        check(standIns.count == pagesBefore && windowBrowser.page == nil, "opening Ariadne with no last page loads nothing")
        check(windowBrowser.addressFocused && window.firstResponder is NSTextView && !(window.firstResponder is AttachmentTextView),
              "opening Ariadne with no page puts the keyboard in its address bar (keyboard on \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing"))")
        let startShot = bitmap(host)
        save(startShot, "ariadne-start-midnight"); saveTitleBar(startShot, host: host, "ariadne-title-midnight")
        guard let ariadneFrame = AgentTestWorkbench.drawerFrames["ariadne"] else { throw nativeFailure("Ariadne's drawer wasn't drawn") }
        check(abs(ariadneFrame.width - Ariadne.defaultWidth) < 1, "Ariadne opens at its own default width, \(Int(Ariadne.defaultWidth)) pt (drawn \(Int(ariadneFrame.width)))")
        library.setDrawer(.future, open: true); settle(host)
        if let futureFrame = AgentTestWorkbench.drawerFrames["future"] {
            check(abs(futureFrame.maxX - ariadneFrame.maxX) < 0.5 && abs(futureFrame.minY - ariadneFrame.minY) < 0.5 && abs(futureFrame.maxY - ariadneFrame.maxY) < 0.5,
                  "Ariadne sits where Future does: beside the rail, under the room header, above the bottom edge (Ariadne \(ariadneFrame), Future \(futureFrame))")
        } else { check(false, "Future's drawer drawn for the placement comparison") }
        library.setDrawer(.ariadne, open: true); settle(host)

        // Return on a site name loads it, and the keyboard moves into the page.
        windowBrowser.focusAddress(); settle(host)
        typeText("example.com", in: window)
        key("\r", keyCode: 36, in: window); settle(host)
        guard let shown = standIns.last, standIns.count == pagesBefore + 1 else { throw nativeFailure("typing an address and Return didn't make a page") }
        check(shown.calls == ["load https://example.com"], "typing example.com and Return loads https://example.com (\(shown.calls))")
        check(windowBrowser.keyboardInPage(window) && !windowBrowser.addressFocused, "after Return the keyboard is in the page")
        check(shown.pageView.window === window && shown.pageView.frame.width > 300, "the page shows in the drawer (\(Int(shown.pageView.frame.width)) pt wide)")
        let pageShot = bitmap(host)
        save(pageShot, "ariadne-page-midnight"); saveTitleBar(pageShot, host: host, "ariadne-title-midnight-page")

        // Esc in the page goes to the page; ⌘[ and ⌘] go Back and Forward.
        check(library.drawer == .ariadne && windowBrowser.keyboardInPage(window), "before Esc: Ariadne is open and the keyboard is in its page")
        esc(window)
        check(library.drawer == .ariadne && shown.pageView.keys.contains(53), "Esc with the keyboard in the page goes to the page; Ariadne stays open")
        _ = windowBrowser.go("second.example"); windowBrowser.focusPage(); settle(host)
        key("[", keyCode: 33, flags: .command, in: window); settle(host)
        check(shown.calls.last == "back" && windowBrowser.state.url?.host == "example.com", "⌘[ in the page goes Back")
        key("]", keyCode: 30, flags: .command, in: window); settle(host)
        check(shown.calls.last == "forward" && windowBrowser.state.url?.host == "second.example", "⌘] in the page goes Forward")
        key("r", keyCode: 15, flags: .command, in: window); settle(host)
        check(shown.calls.last == "reload", "⌘R in the page reloads it")

        // A notice line, then ⌘L and Esc in the address bar.
        windowBrowser.pageNotice(.otherApp(url("zoommtg://zoom.us/join?confno=1"))); settle(host)
        check(AgentTestWorkbench.shown["ariadne.notice"] != nil && openedOutside.allSatisfy { $0.scheme != "zoommtg" }, "a link for another app shows a notice and opens nothing")
        save(bitmap(host), "ariadne-notice-midnight")
        windowBrowser.notice = nil
        key("l", keyCode: 37, flags: .command, in: window); settle(host)
        check(windowBrowser.addressFocused, "⌘L puts the keyboard in the address bar")
        let pauseCount = shown.calls.filter { $0 == "pause" }.count
        check(library.drawer == .ariadne && windowBrowser.addressFocused, "before Esc: Ariadne is open and the keyboard is in its address bar")
        esc(window); settle(host)
        check(library.drawer == nil, "Esc in the address bar closes Ariadne")
        check(shown.calls.filter { $0 == "pause" }.count == pauseCount + 1 && windowBrowser.page === shown, "closing Ariadne stops sound and video; the page is kept")

        // Reopening shows the same page, where it was, without loading it again.
        let loadsBefore = shown.calls.filter { $0.hasPrefix("load") }.count
        library.setDrawer(.ariadne, open: true); settle(host)
        check(windowBrowser.page === shown && shown.pageView.window === window && shown.calls.filter { $0.hasPrefix("load") }.count == loadsBefore && standIns.count == pagesBefore + 1,
              "reopening Ariadne shows the same page without loading it again")

        // Esc in the chat closes Ariadne; ⌘R in the chat isn't Ariadne's.
        if let composer = ComposerFocus.field(for: team.id, in: window) {
            composer.string = "A draft that must stay as it is"
            window.makeFirstResponder(composer); pump(0.3)
            let reloads = shown.calls.filter { $0 == "reload" }.count
            key("r", keyCode: 15, flags: .command, in: window); settle(host)
            check(shown.calls.filter { $0 == "reload" }.count == reloads, "⌘R in the chat doesn't reload Ariadne's page")
            check(library.drawer == .ariadne && window.firstResponder === composer, "before Esc: Ariadne is open and the keyboard is in the chat")
            esc(window); settle(host)
            check(library.drawer == nil && composer.string == "A draft that must stay as it is", "Esc in the chat closes Ariadne and leaves the draft as it was")
            composer.string = ""
        } else { check(false, "the team room's composer for the Esc check") }

        // Another drawer takes Ariadne's place: the page stops playing and comes back unchanged.
        library.setDrawer(.ariadne, open: true); settle(host)
        let pausesBefore = shown.calls.filter { $0 == "pause" }.count
        library.setDrawer(.future, open: true); settle(host)
        check(library.drawer == .future && shown.calls.filter { $0 == "pause" }.count == pausesBefore + 1, "opening Future in Ariadne's place stops Ariadne's sound and video")
        library.setDrawer(.ariadne, open: true); settle(host)
        check(windowBrowser.page === shown && shown.pageView.window === window, "going back to Ariadne shows its page again")

        // The grip, and a narrow window.
        // A fresh drawer, so the grip's handlers are this drawer's own (a closed drawer's stay registered).
        library.setDrawer(.ariadne, open: false); settle(host)
        AgentTestWorkbench.resizeDrag["ariadne"] = nil
        library.setDrawer(.ariadne, open: true); settle(host)
        print("    grip handlers registered by the reopened drawer: \(AgentTestWorkbench.resizeDrag["ariadne"] != nil)")
        if let grip = AgentTestWorkbench.resizeDrag["ariadne"] {
            let others = widthKeys.dropFirst().map { defaults.object(forKey: $0) as? NSNumber }
            AgentTestWorkbench.drawerFrames["ariadne"] = nil
            // The grip's own drag handlers, in ten steps like a real drag (PanelsWidthTests' way): the
            // handlers are registered again each time the width changes.
            for step in 1...10 { (AgentTestWorkbench.resizeDrag["ariadne"] ?? grip).changed(-120 * CGFloat(step) / 10); pump(0.05) }
            (AgentTestWorkbench.resizeDrag["ariadne"] ?? grip).ended()
            settle(host)
            // Offscreen, no drawer redraws during a drag (Future's grip, the control below, does the
            // same): the width is checked as saved, then drawn after closing and opening again.
            check(abs(defaults.double(forKey: Ariadne.widthKey) - Double(Ariadne.defaultWidth + 120)) < 0.5,
                  "dragging Ariadne's grip 120 pt left saves \(Int(Ariadne.defaultWidth + 120)) pt as its width (saved \(defaults.double(forKey: Ariadne.widthKey)))")
            check(widthKeys.dropFirst().map { defaults.object(forKey: $0) as? NSNumber } == others, "dragging Ariadne's grip leaves every other drawer's width alone")
            library.setDrawer(.ariadne, open: false); settle(host); library.setDrawer(.ariadne, open: true); settle(host)
            check(abs((AgentTestWorkbench.drawerFrames["ariadne"]?.width ?? 0) - (Ariadne.defaultWidth + 120)) < 1, "closed and opened again, Ariadne keeps its dragged width")
            // Control: Future's grip, the same way, in the same window.
            library.setDrawer(.future, open: true); settle(host)
            let futureSaved = defaults.object(forKey: PanelWidths.futureKey)
            if let futureGrip = AgentTestWorkbench.resizeDrag["future"] {
                let before = AgentTestWorkbench.drawerFrames["future"]?.width ?? 0
                AgentTestWorkbench.drawerFrames["future"] = nil
                for step in 1...10 { (AgentTestWorkbench.resizeDrag["future"] ?? futureGrip).changed(-40 * CGFloat(step) / 10); pump(0.05) }
                (AgentTestWorkbench.resizeDrag["future"] ?? futureGrip).ended(); settle(host)
                print("    INFO control, Future's grip, the same drag: before \(before) pt, saved \(defaults.double(forKey: PanelWidths.futureKey)), drawn right after \(AgentTestWorkbench.drawerFrames["future"]?.width ?? 0)")
            }
            defaults.set(futureSaved, forKey: PanelWidths.futureKey)
            library.setDrawer(.ariadne, open: true); settle(host)
        } else { check(false, "Ariadne's grip registered its drag") }
        window.setContentSize(NSSize(width: 1180, height: 1100)); host.frame = NSRect(x: 0, y: 0, width: 1180, height: 1100); settle(host)
        let narrow = AgentTestWorkbench.drawerFrames["ariadne"]?.width ?? 0
        check(narrow < Ariadne.defaultWidth + 120 && narrow >= Ariadne.minimumWidth && abs(defaults.double(forKey: Ariadne.widthKey) - Double(Ariadne.defaultWidth + 120)) < 0.5,
              "a narrow window shrinks Ariadne for the moment (\(Int(narrow)) pt) without changing its saved width")
        save(bitmap(host), "ariadne-narrow-midnight")
        window.setContentSize(NSSize(width: 2300, height: 1100)); host.frame = NSRect(x: 0, y: 0, width: 2300, height: 1100); settle(host)
        check(abs((AgentTestWorkbench.drawerFrames["ariadne"]?.width ?? 0) - (Ariadne.defaultWidth + 120)) < 1, "widening the window brings Ariadne back to its own width")
        // A folder in the drawer (stand-in folder page; the real one is in the WebKit folder suite).
        let windowWebPage = windowBrowser.page
        windowBrowser.pickFolder = { _, _ in folderSite }
        Task { @MainActor in await windowBrowser.chooseFolder(window: window) }
        let chooseUntil = Date().addingTimeInterval(3)
        while windowBrowser.folder == nil, Date() < chooseUntil { pump(0.05) }
        settle(host)
        let folderView = folderStandIns.last
        check(windowBrowser.folder?.name == "site" && folderView?.pageView.window === window && windowWebPage?.view.window == nil,
              "the folder's page shows in the drawer in place of the web page")
        check(windowBrowser.display(windowBrowser.state.url) == "site/", "the address bar reads the folder's name and path")
        save(bitmap(host), "ariadne-folder-midnight")
        windowBrowser.closeFolder(); settle(host)
        check(windowBrowser.folder == nil && windowWebPage?.view.window === window, "Close Folder puts the web page back in the drawer")
        library.setDrawer(.ariadne, open: false); settle(host)
        unmount(window)

        // Pictures in the light (Parchment) theme too.
        if shots != nil {
            defaults.set(ThemeChoice.parchment.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = NSAppearance(named: .aqua)
            if let (light, lightHost, lightLibrary, lightBrowser) = mount(width: 2300, height: 1100, dark: false) {
                lightLibrary.setDrawer(.ariadne, open: true); settle(lightHost)
                let lightShot = bitmap(lightHost)
                save(lightShot, "ariadne-page-parchment"); saveTitleBar(lightShot, host: lightHost, "ariadne-title-parchment")
                lightBrowser.pageNotice(AriadneNotice(text: "This page isn't secure (http, not https), so Ariadne won't open it.", action: .openOutside(url("http://example.com/"))))
                settle(lightHost)
                save(bitmap(lightHost), "ariadne-notice-parchment")
                lightLibrary.setDrawer(.ariadne, open: false); settle(lightHost)
                unmount(light)
            }
        }
        check(openedOutside.allSatisfy { ["mailto", "https"].contains($0.scheme ?? "") } && openedOutside.count == 2, "nothing was opened outside the test except the two stubbed hand-offs")

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        exit(0)
    }
}
