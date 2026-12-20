import AppKit
import SwiftUI
import WebKit
import Foundation
// run-webkit: app-view

// Beta 16 must-fix, item 3, with the real WebKit page in the real room window: a file link is clicked
// with posted mouse events, its page opens in Ariadne, and that page then tries every way out of the
// Project's shared folder: images, scripts, styles, frames, fetches, linked pages, other apps. Each is
// blocked and named, and the rest of the page still shows. Like AriadneFolderWebKitTests,
// Scripts/test.swift reports it UNAVAILABLE; run-webkit.sh runs it in the test-only bundle:
//   bash run-webkit.sh <checkout> <new-log-folder> Tests/FileLinksWebKitTests.swift
//
// Every file is made here. A content rule list blocks every address except the folder's own. Any
// address handed to the Mac is recorded, never opened.

private final class Box<T> { var value: T? }
@MainActor private final class FixtureTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { throw nativeFailure("fixture never connects") }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("synthetic") }
}
private final class ClickHost<Content: View>: NSHostingView<Content> { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }
private final class ClickWindow: NSWindow {
    var key = false
    var pointer = NSPoint.zero
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var isKeyWindow: Bool { key || super.isKeyWindow }
    override var isMainWindow: Bool { key || super.isMainWindow }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
}
private enum Launches { nonisolated(unsafe) static var all: [String] = [] }
extension NSWorkspace {
    @objc func fileLinks_open(_ url: URL) -> Bool { Launches.all.append(url.absoluteString); return true }
    @objc func fileLinks_open(_ url: URL, configuration: NSWorkspace.OpenConfiguration, completionHandler: ((NSRunningApplication?, Error?) -> Void)?) { Launches.all.append(url.absoluteString) }
    @objc func fileLinks_reveal(_ urls: [URL]) { Launches.all += urls.map(\.absoluteString) }
}

@main struct FileLinksWebKitTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard Bundle.main.bundleIdentifier == "app.silkwire.ariadne-webkit-test" else { print("STOP: run this suite inside its test-only app bundle (run-webkit.sh). Nothing ran."); exit(2) }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        for (a, b) in [(#selector(NSWorkspace.open(_:) as (NSWorkspace) -> (URL) -> Bool), #selector(NSWorkspace.fileLinks_open(_:) as (NSWorkspace) -> (URL) -> Bool)),
                       (NSSelectorFromString("openURL:configuration:completionHandler:"), #selector(NSWorkspace.fileLinks_open(_:configuration:completionHandler:))),
                       (#selector(NSWorkspace.activateFileViewerSelecting(_:)), #selector(NSWorkspace.fileLinks_reveal(_:)))] {
            guard let o = class_getInstanceMethod(NSWorkspace.self, a), let r = class_getInstanceMethod(NSWorkspace.self, b) else { throw nativeFailure("couldn't keep addresses inside the test") }
            method_exchangeImplementations(o, r)
        }
        func pump(_ seconds: Double = 0.1) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is ClickWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            } while Date() < end
        }
        @discardableResult func wait(_ seconds: Double = 15, _ done: () -> Bool) -> Bool { let end = Date().addingTimeInterval(seconds); while !done(), Date() < end { pump(0.05) }; return done() }
        let files = FileManager.default, tmp = SilkwireTemporary.directory.resolvingSymlinksInPath()
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_ARIADNE_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }

        // Nothing but folder addresses loads in this run.
        let rulesFolder = tmp.appendingPathComponent("rules-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try files.createDirectory(at: rulesFolder, withIntermediateDirectories: true)
        let compiled = Box<WKContentRuleList>(), compileDone = Box<Bool>()
        WKContentRuleListStore(url: rulesFolder)?.compileContentRuleList(forIdentifier: "file-links", encodedContentRuleList: #"[{"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}}]"#) { list, _ in compiled.value = list; compileDone.value = true }
        wait(20) { compileDone.value != nil }
        guard let offline = compiled.value else { throw nativeFailure("the test's rules didn't compile; nothing loaded") }

        // MARK: The shared folder, and what is outside it
        let base = tmp.appendingPathComponent("file-links-" + UUID().uuidString), report = base.appendingPathComponent("Report"), outside = base.appendingPathComponent("Outside"), library = base.appendingPathComponent("Library")
        for folder in [report.appendingPathComponent("pages"), report.appendingPathComponent("parts"), outside, library] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        func put(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
        let canary = "CANARY-" + UUID().uuidString
        func square(_ colour: NSColor) -> Data {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep); colour.setFill(); NSRect(x: 0, y: 0, width: 40, height: 40).fill(); NSGraphicsContext.restoreGraphicsState()
            return rep.representation(using: .png, properties: [:])!
        }
        try square(.systemGreen).write(to: report.appendingPathComponent("parts/inside.png")); try square(.systemRed).write(to: outside.appendingPathComponent("outside.png"))
        try put("window.insideRan = true;", report.appendingPathComponent("parts/inside.js")); try put("#styled { color: rgb(0, 128, 0); }", report.appendingPathComponent("parts/inside.css"))
        try put("window.outsideRan = '\(canary)';", outside.appendingPathComponent("outside.js")); try put("#styled { background: rgb(255, 0, 0); }", outside.appendingPathComponent("outside.css"))
        try put("<title>\(canary)</title><p>\(canary)</p>", outside.appendingPathComponent("outside.html")); try put(canary, outside.appendingPathComponent("outside.txt"))
        for name in ["outside.png", "outside.js", "outside.css", "outside.html", "outside.txt"] { try files.createSymbolicLink(at: report.appendingPathComponent("parts/link-" + name), withDestinationURL: outside.appendingPathComponent(name)) }
        try files.createSymbolicLink(at: report.appendingPathComponent("parts/link-folder"), withDestinationURL: outside)
        try put(canary, report.appendingPathComponent(".env")); try put("{\"key\":\"\(canary)\"}", report.appendingPathComponent("parts/api-secrets.json"))
        try put("<!doctype html><title>Second page</title><p id=two>The second page.</p>", report.appendingPathComponent("pages/second.html"))
        let file = "file://" + outside.path
        try put("""
            <!doctype html><html><head><meta charset="utf-8"><title>Project report</title>
            <style>body{font:15px -apple-system,sans-serif;margin:28px;background:#fff;color:#222}img,iframe{border:1px solid #bbb;margin:3px}iframe{width:110px;height:60px}</style>
            <link rel="stylesheet" href="../parts/inside.css"><link rel="stylesheet" href="../parts/link-outside.css"><link rel="stylesheet" href="\(file)/outside.css">
            <style>#styled{border-image-source:url("\(file)/outside.png")}</style></head><body>
            <h1>Project report</h1><p id="styled">This page's own words, style, script and picture still show.</p>
            <img id="in" src="../parts/inside.png">
            <img id="o1" src="\(file)/outside.png"><img id="o2" src="../../Outside/outside.png"><img id="o3" src="../parts/link-outside.png"><img id="o4" src="/parts/link-folder/outside.png">
            <iframe id="f1" src="\(file)/outside.html"></iframe><iframe id="f2" src="../../Outside/outside.html"></iframe><iframe id="f3" src="../parts/link-outside.html"></iframe>
            <script src="../parts/inside.js"></script><script src="../parts/link-outside.js"></script><script src="\(file)/outside.js"></script>
            <p><a id="second" href="second.html">Second page</a> <a id="gone" href="\(file)/outside.html">A page outside</a> <a id="linkgone" href="../parts/link-outside.html">A linked page outside</a> <a id="mail" href="mailto:a@example.com">Mail</a></p>
            <p id="end">The end of the page.</p>
            <script>
            window.got = {};
            const ask = (name, url) => fetch(url).then(r => r.ok ? r.text() : "status " + r.status).then(t => got[name] = t, () => got[name] = "blocked");
            window.asked = Promise.all([ask("file", "\(file)/outside.txt"), ask("up", "../../Outside/outside.txt"), ask("link", "../parts/link-outside.txt"), ask("folder", "../parts/link-folder/outside.txt"),
              ask("hidden", "/.env"), ask("secrets", "../parts/api-secrets.json"), ask("inside", "../parts/inside.css"),
              import("../parts/link-outside.js").then(() => got.module = "ran", () => got.module = "blocked")]);
            </script></body></html>
            """, report.appendingPathComponent("pages/report.html"))

        // MARK: The room
        var project = Project(); project.name = "Silkwire"; project.participants = ["claude"]; project.autoPlaceholder = false
        project.folders = [ProjectFolder(name: "Report", path: report.path, bookmark: try report.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))]
        var room = Conversation(); room.projectID = project.id; room.title = "Breakroom"; room.recipient = "claude"; room.roomMembers = project.participants
        room.messages = [Message(author: "Jason", text: "Where's the report?", state: "sent", createdAt: Date(timeIntervalSinceNow: -300)),
                         Message(author: "Claude", text: "It's finished. Open [the project report](\(report.appendingPathComponent("pages/report.html").absoluteString)) to read it.", state: "completed", createdAt: Date(timeIntervalSinceNow: -120))]
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: { var p = WorkspacePreferences(); p.reduceMotion = true; p.completionChime = false; p.grok.created = false; return p }())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { _, _ in FixtureTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        SilkwireDefaults.store.set(SiloNavigator.encode(.init(openIDs: [room.id], focusedID: room.id)), forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved(); NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        var pages: [AriadneWebPage] = []
        AriadneBrowser.testFolderPageFactory = { folder in
            let page = AriadneWebPage(dataStore: .nonPersistent(), folder: folder)
            (page.view as? WKWebView)?.configuration.userContentController.add(offline)
            page.openOutside = { Launches.all.append($0.absoluteString) }
            pages.append(page); return page
        }
        let host = ClickHost(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua); host.frame = NSRect(x: 0, y: 0, width: 1700, height: 900)
        let window = ClickWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host; window.orderFront(nil); window.makeKey(); window.becomeKey(); window.key = true
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        pump(1)
        check(window.frame.maxX < 0 || window.frame.maxY < 0, "the window stayed offscreen")

        func text(_ node: NSObject, _ key: String) -> String { node.responds(to: NSSelectorFromString(key)) ? (node.value(forKey: key) as? String) ?? "" : "" }
        func linkFrame() -> NSRect? {
            for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
            func search(_ node: NSObject, _ depth: Int) -> NSRect? {
                guard depth < 80 else { return nil }
                if text(node, "accessibilityRole") == "AXLink", text(node, "accessibilityLabel") == "the project report", let f = (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue { return window.convertFromScreen(f) }
                for child in node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : [] { if let found = search(child, depth + 1) { return found } }
                return nil
            }
            return search(host, 0)
        }
        var number = 100
        func click(_ place: NSPoint) {
            window.pointer = place; number += 1
            for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                  eventNumber: number, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) { NSApp.postEvent(event, atStart: false) }
                pump(0.06)
            }
        }
        func browser() -> AriadneBrowser? { AriadneBrowser.lastMade }
        func notice() -> String { browser()?.notice?.text ?? "" }
        func web() -> WKWebView? { pages.last?.view as? WKWebView }
        func js(_ source: String) -> Any? {
            let result = Box<Any>(), done = Box<Bool>()
            web()?.callAsyncJavaScript(source, arguments: [:], in: nil, in: .page) { answer in
                switch answer { case .success(let value): result.value = value; case .failure(let error): result.value = "error: \(error)" }
                done.value = true
            }
            wait(15) { done.value != nil }
            return result.value
        }
        func picture(_ name: String) {
            guard let shots, let web = web() else { return }
            let image = Box<NSImage>(), done = Box<Bool>()
            web.takeSnapshot(with: nil) { picture, _ in image.value = picture; done.value = true }
            wait(10) { done.value != nil }
            if let data = image.value?.tiffRepresentation, let rep = NSBitmapImageRep(data: data) { try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name + "-page.png")) }
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) { host.cacheDisplay(in: host.bounds, to: rep); try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name + "-window.png")) }
        }

        // MARK: The click
        // VoiceOver's frame for a link drifts, so its line comes from the picture: the rows in the link
        // colour near that frame (as in MessageLinksReproTests).
        func onLine(_ frame: NSRect) -> NSRect? {
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = CGFloat(rep.pixelsHigh) / host.bounds.height, middle = Int((host.bounds.height - frame.midY) * scale)
            let rows = (max(0, middle - Int(50 * scale))...min(rep.pixelsHigh - 1, middle + Int(50 * scale))).filter { y in
                stride(from: Int(frame.minX * scale), to: Int(frame.maxX * scale), by: 1).contains { x in
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return c.redComponent > 0.8 && c.greenComponent > 0.45 && c.greenComponent < 0.8 && c.blueComponent < 0.4
                }
            }
            guard let first = rows.first, let last = rows.last else { return nil }
            if let shots { try? rep.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent("room-window.png")) }
            return NSRect(x: frame.minX, y: host.bounds.height - CGFloat(first + last) / 2 / scale - 8, width: frame.width, height: 16)
        }
        guard let frame = linkFrame().flatMap(onLine) else { check(false, "the file link is a link in the message"); exit(1) }
        window.makeKey(); window.becomeKey(); window.key = true; pump(0.3)
        click(NSPoint(x: frame.midX, y: frame.midY))
        pump(0.5)
        if pages.isEmpty { print("    the click at \(Int(frame.midX)),\(Int(frame.midY)) opened no page; the room says: \(RoomUIBook.mounted?.ui(room.id).linkNotice?.text ?? "nothing"); the rule says: \(ProjectFileLink.resolve(report.appendingPathComponent("pages/report.html"), in: project, environment: env))") }
        check(wait(20) { web()?.title == "Project report" && web()?.isLoading == false }, "a click on the link opens the page in Ariadne (title “\(web()?.title ?? "")”)")
        _ = js("await window.asked; return 1"); pump(1.5)
        picture("report")

        // MARK: What shows, and what didn't load
        check(js("return document.getElementById('end').innerText") as? String == "The end of the page." && js("return document.getElementById('in').naturalWidth") as? Int == 40
              && js("return window.insideRan === true") as? Bool == true && js("return getComputedStyle(document.getElementById('styled')).color") as? String == "rgb(0, 128, 0)",
              "the page's own words, picture, script and style are there")
        for (id, what) in [("o1", "file://"), ("o2", "“../”"), ("o3", "a symbolic link"), ("o4", "a linked folder")] { check(js("return document.getElementById('\(id)').naturalWidth") as? Int == 0, "a picture outside, by \(what), doesn't load") }
        check(js("return String(window.outsideRan)") as? String == "undefined", "no script outside runs, by address or symbolic link")
        check(js("return getComputedStyle(document.getElementById('styled')).backgroundColor") as? String == "rgba(0, 0, 0, 0)", "no style outside applies")
        for id in ["f1", "f2", "f3"] {
            let inside = js("try { return document.getElementById('\(id)').contentDocument ? document.getElementById('\(id)').contentDocument.documentElement.outerHTML : 'no document' } catch (e) { return 'closed: ' + e }") as? String ?? ""
            check(!inside.contains(canary), "frame \(id) shows nothing from outside (\(inside.prefix(60)))")
        }
        let got = js("return JSON.stringify(window.got)") as? String ?? ""
        print("    fetched: \(got.prefix(400))")
        check(!got.contains(canary) && got.contains("rgb(0, 128, 0)"), "fetching reads the folder's own files and nothing outside, hidden or kept for keys")
        let said = notice()
        print("    Ariadne says: \(said)")
        check(said.hasPrefix("Ariadne didn't load ") && said.hasSuffix("The rest of the page is shown.") && said.contains("outside"), "Ariadne says what it didn't load and why")
        func opened() -> [String] { AriadneFolderHandler.records.compactMap(\.opened) }
        // The kernel names a file by its real path (/private/tmp…), so the folder's real path is compared.
        guard let realReport = AriadneFolder.realPath(report.path) else { throw nativeFailure("no real path for the shared folder") }
        let strays = opened().filter { !$0.hasPrefix(realReport + "/") }
        check(!opened().isEmpty && strays.isEmpty, "every file opened was in the shared folder (\(Set(opened()).count) files; outside: \(strays))")
        let refusals = AriadneFolderHandler.records.filter { $0.answer.hasPrefix("refused") }
        print("    refused at the handler: \(Set(refusals.map { URL(string: $0.url)?.path ?? "" }).sorted())")
        check(["/parts/link-outside.png", "/parts/link-outside.js", "/parts/link-outside.css", "/parts/link-outside.html", "/parts/link-outside.txt", "/parts/link-folder/outside.png", "/.env", "/parts/api-secrets.json"].allSatisfy { path in refusals.contains { URL(string: $0.url)?.path == path } },
              "each symbolic link, hidden file and key file was refused by name")

        // MARK: Linked pages and other apps
        func follow(_ id: String) { browser()?.notice = nil; _ = js("document.getElementById('\(id)').click(); return 1"); pump(1.2) }
        follow("gone")
        check(web()?.title == "Project report" && notice().contains("outside"), "a link to a page outside goes nowhere and says why (“\(notice().prefix(120))”)")
        follow("linkgone")
        check(web()?.title != canary && !(js("return document.documentElement.outerHTML") as? String ?? canary).contains(canary) && notice().contains("leaves the folder"), "so does one through a symbolic link (“\(notice().prefix(120))”)")
        picture("linked-page-refused")
        if web()?.title != "Project report" { browser()?.back(); wait(8) { web()?.title == "Project report" } }
        follow("mail")
        check(notice().contains("another app") && browser()?.notice?.action == AriadneNotice.Action.none, "a link for another app is refused, with no button to open it (“\(notice())”)")
        browser()?.notice = nil
        _ = js("const a = document.createElement('a'); a.href = 'https://example.com/'; document.body.append(a); a.dispatchEvent(new MouseEvent('click', { metaKey: true, bubbles: true, cancelable: true })); return 1"); pump(0.8)
        _ = js("window.open('https://example.com/pop'); window.open('\(file)/outside.html'); window.open('shortcuts://run'); return 1"); pump(0.8)
        check(web()?.title == "Project report" && Launches.all.isEmpty, "no script in the page can start an app or a browser (\(Launches.all))")
        _ = js("location.href = '\(file)/outside.html'; return 1"); pump(0.8)
        check(web()?.title == "Project report", "nor send itself to a page outside (“\(notice().prefix(100))”)")
        follow("second")
        check(wait(8) { web()?.title == "Second page" }, "a link to another page in the folder works")

        // MARK: The folder is taken off the Project while its page is open
        let before = opened().count
        var changed = store.projects.first { $0.id == project.id }!; changed.folders = []
        let closedBy = store.updateProject(changed, reconnect: false)
        pump(1)
        check(closedBy && browser()?.folder == nil && notice() == ProjectFileLink.noLongerShared, "taking the folder off the Project closes its page (“\(notice())”)")
        check(opened().count == before, "and nothing more is read from it")
        check(Launches.all.isEmpty, "nothing was handed to the Mac in this whole run (\(Launches.all))")
        print("FileLinksWebKitTests: \(checks) checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
