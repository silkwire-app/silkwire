import AppKit
import SwiftUI
import Foundation

// Ariadne saved pages (Dec 9): save the page showing with the address bar's star or ⌘D; saved pages
// sit on an optional bar inside Ariadne's drawer, one click each. No new panel, tabs or sidebar change.
// This suite never starts WebKit (a stand-in page names each address's title). The real WebKit page,
// a local page named "Bookmark test", and a quit and reopen between two processes are in
// AriadneSavedPagesWebKitTests (run by the handoff's run-webkit.sh).
// 1. The rules: what can be saved, how a title reads, the list's limit, a damaged list.
// 2. The browser: save, save again, the star, a folder's page, opening a saved page, Clear Website
//    Data, a hidden bar, a relaunch.
// 3. The real window offscreen: ⌘D with the keyboard in the page, the star and a bar page clicked
//    with the mouse, ⌘D outside Ariadne, ⇧⌘B, nothing outside the drawer changes. Pictures.
// Nothing is sent or opened outside the test, and Jason's own preferences are never touched.

@MainActor private final class SavedPagesTransport: NativeAgentTransport {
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

private final class SavedPagesWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// A stand-in page: holds the keyboard, draws its title, and names each address from a table.
@MainActor private final class TitledPage: AriadnePage {
    final class PageView: NSView {
        var heading = ""
        override var acceptsFirstResponder: Bool { true }
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            NSColor(calibratedRed: 0.97, green: 0.97, blue: 0.98, alpha: 1).setFill(); bounds.fill()
            heading.draw(at: NSPoint(x: 32, y: 40), withAttributes: [.font: NSFont.systemFont(ofSize: 28, weight: .semibold), .foregroundColor: NSColor(calibratedWhite: 0.12, alpha: 1)])
            "A stand-in page drawn by the test (WebKit isn't started in this suite).".draw(at: NSPoint(x: 32, y: 88), withAttributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor(calibratedWhite: 0.4, alpha: 1)])
        }
    }
    static var titles: [String: String] = [:]
    let pageView = PageView()
    var view: NSView { pageView }
    weak var events: AriadnePageEvents?
    var loads: [URL] = []
    func load(_ url: URL) {
        loads.append(url)
        var state = AriadnePageState()
        state.url = url; state.title = Self.titles[url.absoluteString] ?? ""; state.secure = url.scheme == "https"; state.canGoBack = loads.count > 1
        pageView.heading = state.title; pageView.needsDisplay = true
        events?.pageCommitted(); events?.pageChanged(state)
    }
    func goBack() {}
    func goForward() {}
    func reload() {}
    func stopLoading() {}
    func pauseMedia() {}
}

@main struct AriadneSavedPagesTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func url(_ text: String) -> URL { URL(string: text)! }
        var pages: [TitledPage] = []
        AriadneBrowser.testPageFactory = { let page = TitledPage(); pages.append(page); return page }
        AriadneBrowser.testClearWebsiteData = {}
        var openedOutside: [URL] = []
        let bookmark = url("http://127.0.0.1:8123/bookmark-test")
        let elsewhere = url("http://127.0.0.1:8123/elsewhere")
        TitledPage.titles = [bookmark.absoluteString: "Bookmark test", elsewhere.absoluteString: "Somewhere else",
                             "https://example.com/": "Example Domain", "https://example.com/long": String(repeating: "A long title ", count: 20)]

        // MARK: 1. The rules
        check(AriadneSavedPages.canSave(url("https://example.com/a?b=1#c")) && AriadneSavedPages.canSave(bookmark), "web pages can be saved: https, and http on this Mac")
        check(!AriadneSavedPages.canSave(url("file:///etc/hosts")) && !AriadneSavedPages.canSave(url("about:blank"))
              && !AriadneSavedPages.canSave(url("ariadne-folder://\(UUID().uuidString)/index.html")) && !AriadneSavedPages.canSave(url("mailto:a@example.invalid"))
              && !AriadneSavedPages.canSave(url("javascript:alert(1)")) && !AriadneSavedPages.canSave(nil),
              "a file, a blank page, a folder's address, another app's link and a script can't be saved")
        check(!AriadneSavedPages.canSave(url("https://name:secret@example.com/")), "an address with a name and password in it is never kept")
        check(AriadneSavedPages.title("  Bookmark\ntest \n", url: bookmark) == "Bookmark test", "a title is kept on one line, trimmed")
        check(AriadneSavedPages.title("", url: url("https://example.com/x")) == "example.com", "a page with no title is named for its site")
        let longTitle = AriadneSavedPages.title(String(repeating: "x", count: 500), url: bookmark)
        check(longTitle.count == AriadneSavedPages.titleLimit && longTitle.hasSuffix("…"), "a very long title is cut to \(AriadneSavedPages.titleLimit) characters")
        check(AriadneSavedPages.barLabel("Bookmark test") == "Bookmark test" && AriadneSavedPages.barLabel(String(repeating: "y", count: 60)).count == AriadneSavedPages.barLabelLimit,
              "the bar shows short titles whole and cuts long ones to \(AriadneSavedPages.barLabelLimit) characters")

        let rulesDefaults = IsolatedDefaults.make()
        let list = AriadneSavedPages.list(for: rulesDefaults)
        check(list === AriadneSavedPages.list(for: rulesDefaults), "every window's Ariadne shares one list per preferences store")
        check(list.pages.isEmpty && list.barWanted && !list.barShown, "at first nothing is saved and the bar takes no room")
        guard case .saved(let first) = list.save(title: "Bookmark test", url: bookmark) else { check(false, "a page saves"); exit(1) }
        check(list.pages == [first] && list.barShown, "a saved page is on the list and the bar shows")
        check(list.save(title: "Other name", url: bookmark) == .alreadySaved(first) && list.pages.count == 1, "saving the same address again changes nothing")
        check(list.save(title: "x", url: url("file:///tmp/x.html")) == .notWeb && list.pages.count == 1, "a file's address isn't saved")
        let stored = rulesDefaults.data(forKey: AriadneSavedPages.key).flatMap { try? JSONDecoder().decode([AriadneSavedPage].self, from: $0) }
        check(stored == [first], "the list is kept with Ariadne's settings (\(AriadneSavedPages.key))")
        list.remove(first.id)
        check(list.pages.isEmpty && !list.barShown, "removing the only page empties the list; the bar goes")
        for index in 0..<AriadneSavedPages.limit { list.save(title: "Page \(index)", url: url("https://example.com/\(index)")) }
        check(list.pages.count == AriadneSavedPages.limit && list.save(title: "One more", url: url("https://example.com/more")) == .full,
              "the list stops at \(AriadneSavedPages.limit) pages and says so")
        // A damaged or hand-edited list: only web pages, once each, are read back.
        let damaged = [AriadneSavedPage(title: "Kept", url: url("https://example.com/kept")), AriadneSavedPage(title: "File", url: url("file:///etc/hosts")),
                       AriadneSavedPage(title: "Again", url: url("https://example.com/kept")), AriadneSavedPage(title: "Secret", url: url("https://a:b@example.com/")),
                       AriadneSavedPage(title: "", url: url("https://example.org/"))]
        rulesDefaults.set(try JSONEncoder().encode(damaged), forKey: AriadneSavedPages.key)
        list.load()
        check(list.pages.map(\.title) == ["Kept", "example.org"], "a damaged list reads back only its web pages, once each (\(list.pages.map(\.title)))")
        rulesDefaults.set(Data("not json".utf8), forKey: AriadneSavedPages.key)
        list.load()
        check(list.pages.isEmpty, "an unreadable list reads as empty, without a crash")

        // MARK: 2. The browser, with a stand-in page
        let defaults = IsolatedDefaults.make()
        let browser = AriadneBrowser(defaults: defaults)
        browser.openOutside = { openedOutside.append($0) }
        browser.drawerOpened()
        check(browser.saveCurrentPage() == .notWeb && browser.notice?.text == "There's no page to save yet." && browser.saved.pages.isEmpty,
              "⌘D with no page open saves nothing and says so")
        browser.go(bookmark.absoluteString)
        check(browser.state.title == "Bookmark test" && browser.canSaveCurrent && browser.currentSaved == nil, "the local page shows; it can be saved")
        guard case .saved(let saved) = browser.saveCurrentPage() else { check(false, "⌘D saves the page"); exit(1) }
        check(saved.title == "Bookmark test" && saved.url == bookmark && browser.currentSaved == saved && browser.notice == nil,
              "⌘D saves the page under its title; the star fills; no notice while the bar shows")
        check(browser.saveCurrentPage() == .alreadySaved(saved) && browser.notice?.text == "“Bookmark test” is already saved." && browser.saved.pages.count == 1,
              "⌘D again changes nothing and says it's already saved")
        browser.notice = nil
        browser.toggleCurrentSaved()
        check(browser.currentSaved == nil && browser.saved.pages.isEmpty, "the filled star takes the page off the list")
        browser.toggleCurrentSaved()
        check(browser.currentSaved?.title == "Bookmark test" && browser.saved.pages.count == 1, "the empty star saves it again")
        browser.go(elsewhere.absoluteString)
        let loadsBefore = pages.first?.loads.count ?? 0
        check(browser.state.title == "Somewhere else" && browser.currentSaved == nil, "another page shows; its star is empty")
        check(browser.openSaved(browser.saved.pages[0]) && pages.count == 1 && pages[0].loads.count == loadsBefore + 1 && pages[0].loads.last == bookmark
              && browser.state.title == "Bookmark test" && browser.currentSaved != nil,
              "opening a saved page loads it in the same page (no new page or tab)")
        check(!browser.openSaved(AriadneSavedPage(title: "Planted", url: url("file:///etc/hosts"))) && browser.notice?.text == Ariadne.refusedNotWeb && pages[0].loads.last == bookmark,
              "a planted file address on the list is refused when clicked; nothing loads")
        browser.notice = nil

        // A folder's preview: its pages can't be saved; a saved page closes the folder like any web address.
        let folder = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("saved-pages-site-" + UUID().uuidString.prefix(8), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("<title>Site</title>".utf8).write(to: folder.appendingPathComponent("index.html"))
        var released = 0
        let folderBrowser = AriadneBrowser(defaults: defaults, access: AriadneFolderAccess(bookmark: { _ in Data("bookmark".utf8) }, open: { _ in (folder, false, { released += 1 }) }))
        folderBrowser.openOutside = { openedOutside.append($0) }
        folderBrowser.drawerOpened()
        folderBrowser.openFolder(folder)
        check(folderBrowser.folder != nil && !folderBrowser.canSaveCurrent && folderBrowser.currentSaved == nil, "a folder's page can't be saved (the star is off)")
        check(folderBrowser.saveCurrentPage() == .notWeb && folderBrowser.notice?.text == AriadneBrowser.folderNotSaved && folderBrowser.saved.pages.count == 1,
              "⌘D on a folder's page saves nothing and says why")
        check(folderBrowser.openSaved(folderBrowser.saved.pages[0]) && folderBrowser.folder == nil && released == 1 && folderBrowser.state.title == "Bookmark test",
              "a saved page opened from a folder's page closes the folder and gives its access back")

        // Clear Website Data leaves saved pages alone.
        let cleared = Box()
        Task { @MainActor in await browser.clearEverything(); cleared.done = true }
        let until = Date().addingTimeInterval(5)
        while !cleared.done, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        check(cleared.done && browser.saved.pages.map(\.title) == ["Bookmark test"] && defaults.string(forKey: Ariadne.lastPageKey) == nil,
              "Clear Website Data forgets the last page but keeps saved pages")

        // A hidden bar: saving says where the page went.
        browser.saved.setBarWanted(false)
        browser.go("https://example.com/")
        browser.notice = nil
        browser.saveCurrentPage()
        check(browser.notice?.text == "Saved “Example Domain”. The saved pages bar is hidden: ··· › Show Saved Pages Bar." && !browser.saved.barShown
              && defaults.object(forKey: AriadneSavedPages.barKey) as? Bool == false,
              "with the bar hidden, saving says the page is saved and how to show the bar; the choice is kept")
        browser.saved.setBarWanted(true)
        browser.notice = nil

        // A relaunch: a new browser reads the same list from the same settings.
        let relaunched = AriadneBrowser(defaults: defaults)
        check(relaunched.saved.pages.map(\.title) == ["Bookmark test", "Example Domain"] && relaunched.saved.barShown, "a new browser (a relaunch) has the same saved pages, in order")

        // MARK: 3. The real window, offscreen
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("AriadneSaved-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let environment = ProcessInfo.processInfo.environment
        let shots = (environment["SILKWIRE_ARIADNE_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/ariadne-saved-shots" }).map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }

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
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in SavedPagesTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        let appDefaults = SilkwireDefaults.store
        for key in [Ariadne.widthKey, Ariadne.lastPageKey, AriadneSavedPages.key, AriadneSavedPages.barKey] { appDefaults.removeObject(forKey: key) }
        appDefaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        appDefaults.set(600.0, forKey: "room.width.v1"); appDefaults.set(600.0, forKey: "silo.width")
        appDefaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AgentTestWorkbench.recording = true

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is SavedPagesWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func settle(_ host: NSView) { for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) } }
        func bitmap(_ host: NSView) -> NSBitmapImageRep? {
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        func save(_ rep: NSBitmapImageRep?, _ name: String, crop: CGRect? = nil, host: NSView? = nil) {
            guard let shots, var rep else { return }
            if let crop, let host, let image = rep.cgImage {
                let scale = CGFloat(rep.pixelsWide) / host.bounds.width
                if let cut = image.cropping(to: CGRect(x: crop.minX * scale, y: crop.minY * scale, width: crop.width * scale, height: crop.height * scale).integral) { rep = NSBitmapImageRep(cgImage: cut) }
            }
            if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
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
        func key(_ characters: String, keyCode: UInt16, flags: NSEvent.ModifierFlags = [], in window: NSWindow) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: characters,
                                                   charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.4)
        }
        var clicks = 0
        /// A real mouse click (down, then up) on a marked control, in the window's own coordinates.
        func click(_ mark: String, in window: NSWindow, host: NSView) -> Bool {
            guard let frame = AgentTestWorkbench.shown[mark] else { return false }
            let point = NSPoint(x: frame.midX, y: host.bounds.height - frame.midY)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { return false }
                NSApp.postEvent(event, atStart: false)
                pump(0.1)
            }
            clicks += 1
            pump(0.4)
            return true
        }
        func mount(dark: Bool) -> (SavedPagesWindow, NSHostingView<AnyView>, AlexandriaState, AriadneBrowser)? {
            AlexandriaState.initialDrawer = nil
            AgentTestWorkbench.drawerFrames = [:]
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, dark ? .dark : .light)))
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: 2000, height: 1000)
            let window = SavedPagesWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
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

        guard let (window, host, library, windowBrowser) = mount(dark: true) else { check(false, "the room window opens offscreen"); exit(1) }
        check(windowBrowser.saved === AriadneSavedPages.list(for: appDefaults) && windowBrowser.saved.pages.isEmpty, "the window's Ariadne uses the app's saved pages (empty in this test)")
        library.setDrawer(.ariadne, open: true); settle(host)
        let beforeBar = bitmap(host)
        check(AgentTestWorkbench.shown["ariadne.star"] != nil && AgentTestWorkbench.shown["ariadne.savedBar"] == nil,
              "the drawer has a star in its address bar; with nothing saved there's no bar")
        let pageTopBefore = windowBrowser.shownPage?.view.convert(windowBrowser.shownPage?.view.bounds ?? .zero, to: nil).maxY ?? 0
        windowBrowser.go(bookmark.absoluteString); windowBrowser.focusPage(); settle(host)
        check(windowBrowser.keyboardInPage(window) && windowBrowser.state.title == "Bookmark test", "the local page shows and the keyboard is in it")
        let pageTop = windowBrowser.shownPage?.view.convert(windowBrowser.shownPage?.view.bounds ?? .zero, to: nil).maxY ?? 0
        let noBarPicture = bitmap(host)
        save(noBarPicture, "ariadne-saved-0-no-bar-midnight")

        key("d", keyCode: 2, flags: .command, in: window); settle(host)
        check(windowBrowser.currentSaved?.title == "Bookmark test" && appDefaults.data(forKey: AriadneSavedPages.key) != nil, "⌘D with the keyboard in the page saves it")
        check(AgentTestWorkbench.shown["ariadne.savedBar"] != nil && AgentTestWorkbench.shown["ariadne.saved.0"] != nil, "the bar appears inside the drawer with the saved page on it")
        if let bar = AgentTestWorkbench.shown["ariadne.savedBar"], let address = AgentTestWorkbench.shown["ariadne.address"], let drawer = AgentTestWorkbench.drawerFrames["ariadne"] {
            check(bar.minY >= address.maxY && drawer.contains(bar.insetBy(dx: 1, dy: 1)) && bar.height <= 32,
                  "the bar sits under the address bar, inside Ariadne's drawer, \(Int(bar.height)) pt tall")
        } else { check(false, "the bar sits under the address bar, inside Ariadne's drawer") }
        let pageTopWithBar = windowBrowser.shownPage?.view.convert(windowBrowser.shownPage?.view.bounds ?? .zero, to: nil).maxY ?? 0
        check(pageTopWithBar < pageTop && pageTop - pageTopWithBar <= 32, "the page gives up only the bar's height (\(Int(pageTop - pageTopWithBar)) pt; before any page \(Int(pageTopBefore)))")
        let withBar = bitmap(host)
        save(withBar, "ariadne-saved-1-bar-midnight")
        if let drawer = AgentTestWorkbench.drawerFrames["ariadne"] { save(withBar, "ariadne-saved-1-bar-midnight-top", crop: CGRect(x: drawer.minX, y: drawer.minY, width: drawer.width, height: 150), host: host) }
        // Nothing outside the drawer changes: the rail, sidebar and room are the same pixels with or without the bar.
        if let a = noBarPicture, let b = withBar, let drawer = AgentTestWorkbench.drawerFrames["ariadne"] {
            let outside = differing(a, b, in: CGRect(x: 0, y: 0, width: drawer.minX - 1, height: host.bounds.height), host: host)
            check(outside == 0, "saving a page changes nothing outside Ariadne's drawer: rail, sidebar and room are unchanged (\(outside) pixels differ)")
        } else { check(false, "pictures for the outside-the-drawer comparison") }
        check(Set(AgentTestWorkbench.drawerFrames.keys) == ["ariadne"] && library.drawer == .ariadne, "still one drawer, Ariadne's: no new panel")
        _ = beforeBar

        // The star, with the mouse.
        windowBrowser.go(elsewhere.absoluteString); settle(host)
        check(click("ariadne.star", in: window, host: host) && windowBrowser.currentSaved?.title == "Somewhere else" && windowBrowser.saved.pages.count == 2,
              "clicking the empty star saves the page showing")
        check(AgentTestWorkbench.shown["ariadne.saved.1"] != nil, "the bar shows both saved pages")
        save(bitmap(host), "ariadne-saved-2-star-filled-midnight")
        if let drawer = AgentTestWorkbench.drawerFrames["ariadne"] { save(bitmap(host), "ariadne-saved-2-star-filled-midnight-top", crop: CGRect(x: drawer.minX, y: drawer.minY, width: drawer.width, height: 150), host: host) }
        check(click("ariadne.star", in: window, host: host) && windowBrowser.currentSaved == nil && windowBrowser.saved.pages.map(\.title) == ["Bookmark test"],
              "clicking the filled star takes the page off the list")

        // One click on the bar opens the saved page.
        let page = pages.last
        let loadsBeforeClick = page?.loads.count ?? 0
        let clicksBefore = clicks
        check(click("ariadne.saved.0", in: window, host: host) && clicks - clicksBefore == 1 && page?.loads.count == loadsBeforeClick + 1 && page?.loads.last == bookmark
              && windowBrowser.state.title == "Bookmark test" && windowBrowser.shownPage === page,
              "one click on “Bookmark test” in the bar opens it in the same page")
        check(windowBrowser.keyboardInPage(window), "after the click the keyboard is in the page")

        // ⌘D outside Ariadne is left to the rest of the window.
        windowBrowser.go(elsewhere.absoluteString); settle(host)
        window.makeFirstResponder(nil); pump(0.2)
        key("d", keyCode: 2, flags: .command, in: window); settle(host)
        check(!windowBrowser.keyboardInPage(window) && windowBrowser.currentSaved == nil && windowBrowser.saved.pages.count == 1, "⌘D with the keyboard outside Ariadne saves nothing")

        // ⇧⌘B hides and shows the bar (in the page, like ⌘D).
        windowBrowser.focusPage(); pump(0.2)
        key("b", keyCode: 11, flags: [.command, .shift], in: window); settle(host)
        check(!windowBrowser.saved.barWanted && AgentTestWorkbench.shown["ariadne.savedBar"] == nil && windowBrowser.saved.pages.count == 1, "⇧⌘B hides the bar; the saved page stays saved")
        save(bitmap(host), "ariadne-saved-3-bar-hidden-midnight")
        key("b", keyCode: 11, flags: [.command, .shift], in: window); settle(host)
        check(windowBrowser.saved.barWanted && AgentTestWorkbench.shown["ariadne.savedBar"] != nil, "⇧⌘B shows it again")

        // The drawer closed and opened: the bar is still there.
        library.setDrawer(.ariadne, open: false); settle(host)
        check(AgentTestWorkbench.shown["ariadne.savedBar"] == nil, "closing the drawer takes the bar with it (it lives in the drawer)")
        library.setDrawer(.ariadne, open: true); settle(host)
        check(AgentTestWorkbench.shown["ariadne.saved.0"] != nil, "reopening the drawer shows the bar again")
        library.setDrawer(.ariadne, open: false); settle(host)
        unmount(window)

        // A second window, Parchment: same list, for the picture.
        if shots != nil {
            appDefaults.set(ThemeChoice.parchment.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = NSAppearance(named: .aqua)
            if let (light, lightHost, lightLibrary, lightBrowser) = mount(dark: false) {
                lightLibrary.setDrawer(.ariadne, open: true); settle(lightHost)
                lightBrowser.saveCurrentPage(); lightBrowser.go("https://example.com/long"); lightBrowser.saveCurrentPage(); settle(lightHost)
                check(lightBrowser.saved.pages.count == 3, "a second window's Ariadne shares the list and adds to it")
                let shot = bitmap(lightHost)
                save(shot, "ariadne-saved-4-bar-parchment")
                if let drawer = AgentTestWorkbench.drawerFrames["ariadne"] { save(shot, "ariadne-saved-4-bar-parchment-top", crop: CGRect(x: drawer.minX, y: drawer.minY, width: drawer.width, height: 150), host: lightHost) }
                lightLibrary.setDrawer(.ariadne, open: false); settle(lightHost)
                unmount(light)
            }
        }
        check(openedOutside.isEmpty, "nothing was opened outside the test")

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { print("\(failures) FAILED"); exit(1) }
        exit(0)
    }
}

private final class Box { var done = false }
