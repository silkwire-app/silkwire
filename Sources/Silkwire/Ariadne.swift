import Foundation
import AppKit

/// Ariadne: a web browser in a drawer, opened from the rail like Alexandria, Future and Workbench
/// (Jason, Dec 5). It shows one page at a time in Apple's own web view (WebKit, the engine Safari
/// uses), with Back, Forward, Reload and an address bar that also searches.
///
/// What it is and isn't:
/// - It's Jason's browser. Teammates can't see it, read it or drive it.
/// - Sites he signs in to stay signed in between launches (Jason, Dec 5: "Remember, like Safari"),
///   in Ariadne's own website storage. Nothing is shared with Safari or his other browsers, and
///   "Clear Website Data…" wipes it.
/// - It opens web pages (https) only. Local files, scripts typed as addresses and links that start
///   another app are refused or asked about first.
/// - Pages can be saved with the address bar's star or ⌘D and opened from an optional bar under
///   the toolbar (Dec 9, `AriadneSavedPages`).
/// - Closing the drawer keeps the page where it was (and pauses anything playing); reopening it
///   shows the same page. The last page also comes back after a relaunch.
///
/// This file holds the rules and the browser's state; `AriadneWebPage` is the WebKit page and
/// `AriadneView` the drawer. The rules here never start WebKit, so tests can check them anywhere.
enum Ariadne {
    static let name = "Ariadne"
    // Its mark is the Silkwire spider alone, with no thread (Jason, Dec 11), drawn by AriadneSpider
    // on the rail, in the title bar and on the start page.
    /// The spider's height beside the title, as tall as the icon box it has always had there.
    static let titleMarkHeight: CGFloat = 15
    /// On the start page: the height of the web it replaced (Jason, Dec 11: "the spider, like everywhere else").
    static let startMarkHeight: CGFloat = 38
    /// The drawer's own remembered width (every drawer keeps its own, Panels round 3).
    static let widthKey = "ariadne.panelWidth.v1"
    /// The page Ariadne showed last, reopened after a relaunch (http and https only).
    static let lastPageKey = "ariadne.lastPage.v1"
    /// Wide enough for most sites' desktop layout; a narrow window still shrinks it for the moment.
    static let defaultWidth: CGFloat = 960
    static let minimumWidth: CGFloat = PanelDrawer.minimumWidth
    /// Its own maximum (Beta 17), wider than the reading drawers' 1500: web pages use the room.
    static let maximumWidth: CGFloat = 2400
    /// Past this width Ariadne widens only while one whole room still shows beside it. Up to it, a
    /// narrow window limits Ariadne as it always has, so a width saved before Beta 17 opens the same.
    static let widthBeforeRoomRule: CGFloat = SiloLayout.maximumReaderWidth
    /// Ariadne's own website storage (cookies, sign-ins, site data), apart from the rest of Silkwire.
    static let websiteDataID = UUID(uuidString: "C6601BA5-03A5-4B4F-910E-C8E62F4B0C56")!

    /// The drawer's width in a detail area this wide (the window without its sidebar): Jason's width
    /// within Ariadne's limits, by the rule every drawer shares (`PanelDrawer.width`). Anything past
    /// `widthBeforeRoomRule` also leaves a whole room, at its chosen width, clear on the left.
    static func width(detailWidth: CGFloat, preferred: CGFloat, roomWidth: CGFloat = SiloLayout.defaultRoomWidth) -> CGFloat {
        let wanted = min(max(preferred.isFinite ? preferred : defaultWidth, minimumWidth), maximumWidth)
        let shared = PanelDrawer.width(detailWidth: detailWidth, wanted: min(wanted, widthBeforeRoomRule))
        guard wanted > widthBeforeRoomRule, detailWidth.isFinite else { return shared }
        let oneRoom = SiloLayout.clampedRoomWidth(roomWidth) + SiloLayout.outerMargin * 2
        let besideRoom = detailWidth - WorkbenchLayout.railWidth - PanelDrawer.edgeGap - oneRoom
        return max(shared, min(wanted, besideRoom))
    }

    // MARK: The address bar

    /// What Ariadne does with what was typed in its address bar.
    enum Address: Equatable {
        /// A web address: load it.
        case page(URL)
        /// Words: search for them.
        case search(URL)
        /// A link for another app (mailto:, tel:, zoommtg: and the like): only opened if Jason says so.
        case otherApp(URL)
        /// Something Ariadne won't open (a local file, a script, an unreadable address), and why.
        case refused(String)
        case empty
    }

    static let refusedNotWeb = "Ariadne opens web pages only (https). It doesn't open files on this Mac or run scripts typed as an address."
    static let refusedLocalPath = "That's a path on this Mac. Ariadne doesn't open files from the address bar: open a project's folder with ··· › Open Folder…"
    static let refusedFolderAddress = "That's a folder's address. Folders open with ··· › Open Folder…, never from a web page or the address bar."

    static func resolve(_ typed: String) -> Address {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }
        guard text.utf8.count <= 8_192 else { return .refused("That address is too long to open.") }
        // A path on this Mac is never searched: the search engine would get the path. Ariadne 2:
        // folders open with ··· › Open Folder… instead.
        if text.hasPrefix("/") || text.hasPrefix("~/") { return .refused(refusedLocalPath) }
        // Words with spaces between them are a search, even when one of them looks like a site,
        // except a file's or a folder's address with a space in its path: refused like any other.
        if text.contains(where: { $0.isWhitespace }) {
            switch scheme(of: text) {
            case "file": return .refused(refusedNotWeb)
            case AriadneFolder.scheme: return .refused(refusedFolderAddress)
            default: return .search(searchURL(text))
            }
        }
        // "localhost:3000", "192.168.1.20:8080/admin", "example.com:8443": a site and a port, not a scheme.
        if let hostPort = hostAndPort(text) {
            guard let url = URL(string: (isLocal(hostPort.host) ? "http://" : "https://") + text) else { return .search(searchURL(text)) }
            return .page(url)
        }
        if let scheme = scheme(of: text) {
            switch scheme {
            case "http", "https":
                guard let url = URL(string: text), let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
                    return .refused("That isn't a complete web address.")
                }
                return .page(url)
            case "about":
                return text.lowercased() == "about:blank" ? .page(URL(string: "about:blank")!) : .refused(refusedNotWeb)
            case "file", "javascript", "data", "blob", "view-source", "ftp", "ws", "wss":
                return .refused(refusedNotWeb)
            case AriadneFolder.scheme:
                // A folder's address only opens in its own preview (··· › Open Folder…).
                return .refused(refusedFolderAddress)
            default:
                guard let url = URL(string: text) else { return .refused("That isn't a complete address.") }
                return .otherApp(url)
            }
        }
        if let host = siteHost(text) {
            guard let url = URL(string: (isLocal(host) ? "http://" : "https://") + text), url.host != nil else { return .search(searchURL(text)) }
            return .page(url)
        }
        return .search(searchURL(text))
    }

    /// A search for these words (Google, Safari's default; one line to change).
    static func searchURL(_ words: String) -> URL {
        // Only unreserved characters stay as they are: "+" and "&" in "c++ & rust" must reach the
        // search as themselves, never as a space or a second field.
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let query = words.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
        return URL(string: "https://www.google.com/search?q=" + query)!
    }

    /// The scheme at the start of an address ("https" in "https://…", "mailto" in "mailto:…"), lowercased.
    static func scheme(of text: String) -> String? {
        guard let colon = text.firstIndex(of: ":"), colon > text.startIndex else { return nil }
        let candidate = text[..<colon]
        guard let first = candidate.unicodeScalars.first, CharacterSet.letters.contains(first), first.isASCII,
              candidate.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "+-.".unicodeScalars.contains($0)) }) else { return nil }
        return candidate.lowercased()
    }

    /// The host and port of "host:port[/…]" typed without a scheme. The host must be a site name with
    /// a dot, "localhost" or an IP address, so "tel:555" is still a link for another app.
    static func hostAndPort(_ text: String) -> (host: String, port: Int)? {
        let head = text.prefix { !"/?#".contains($0) }
        let host: Substring, portText: Substring
        if head.hasPrefix("[") {
            guard let close = head.firstIndex(of: "]"), head.index(after: close) < head.endIndex, head[head.index(after: close)] == ":" else { return nil }
            host = head[head.startIndex...close]; portText = head[head.index(close, offsetBy: 2)...]
        } else {
            let parts = head.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            host = parts[0]; portText = parts[1]
        }
        guard !portText.isEmpty, portText.count <= 5, portText.allSatisfy(\.isASCII), portText.allSatisfy(\.isNumber),
              let port = Int(portText), (1...65_535).contains(port) else { return nil }
        let name = String(host)
        guard isLocal(name) || siteHost(name) != nil else { return nil }
        return (name, port)
    }

    /// The host of a site name typed without a scheme ("example.com", "docs.swift.org/x"), or nil
    /// for words. A site name has dot-separated labels and ends in a real-looking top-level name.
    static func siteHost(_ text: String) -> String? {
        let host = String(text.prefix { !"/?#".contains($0) })
        if isLocal(host) { return host }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty && $0.count <= 63 }),
              labels.allSatisfy({ $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }),
              labels.allSatisfy({ !$0.hasPrefix("-") && !$0.hasSuffix("-") }),
              let top = labels.last, top.count >= 2, top.allSatisfy(\.isLetter) || top.lowercased().hasPrefix("xn--") else { return nil }
        return host
    }

    /// This Mac or the local network: localhost, a .local name or an IP address. These open over
    /// plain http when no scheme is typed (a development server rarely has https).
    static func isLocal(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if name == "localhost" || name.hasSuffix(".localhost") || name.hasSuffix(".local") { return true }
        let octets = name.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4, octets.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) && (Int($0) ?? 256) <= 255 }) { return true }
        return name.contains(":") && name.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
    }

    // MARK: Where a page may go

    /// What Ariadne does when a page navigates somewhere.
    enum Route: Equatable {
        case allow
        /// A link for another app: Jason is asked first.
        case otherApp(URL)
        case refuse
    }

    static func route(_ url: URL, mainFrame: Bool) -> Route {
        switch url.scheme?.lowercased() ?? "" {
        case "http", "https", "about": return .allow
        // Pages build their own downloads and viewers from blob: addresses; data: only inside a page.
        case "blob": return .allow
        case "data": return mainFrame ? .refuse : .allow
        case "file", "javascript", "": return .refuse
        // A folder's address, from the browsing page: websites can't reach a folder.
        case AriadneFolder.scheme: return .refuse
        default: return mainFrame ? .otherApp(url) : .refuse
        }
    }

    /// An http or https address, the only kind Ariadne remembers or hands to Jason's own browser.
    static func isWeb(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host?.isEmpty == false
    }

    /// How an address reads in the bar: the full address, except a blank page reads as nothing.
    static func display(_ url: URL?) -> String {
        guard let url, url.absoluteString != "about:blank" else { return "" }
        return url.absoluteString
    }

    /// A download's file name made safe to save: no folders, no hidden-file dot, never empty.
    static func safeFileName(_ suggested: String) -> String {
        var name = suggested.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        name = name.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        while name.hasPrefix(".") { name.removeFirst() }
        return name.isEmpty ? "Download" : String(name.prefix(255))
    }

    /// The name Ariadne adds to WebKit's user agent: Safari's own version on this Mac, since the
    /// engine is Safari's. Without it, some sites serve a reduced page to an unnamed WebKit browser.
    static var applicationNameForUserAgent: String {
        let installed = Bundle(path: "/Applications/Safari.app")?.infoDictionary?["CFBundleShortVersionString"] as? String
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        // macOS 14 ships Safari 17 and macOS 15 Safari 18; from macOS 26 they share a number.
        let version = installed ?? (major >= 26 ? "\(major).0" : "\(major + 3).0")
        return "Version/\(version) Safari/605.1.15"
    }
}

// MARK: A page, as the browser sees it

/// What the drawer shows about the page.
struct AriadnePageState: Equatable {
    var title = ""
    var url: URL?
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    var progress = 0.0
    /// Everything on the page came over https.
    var secure = false
}

/// A line under the toolbar: something that went wrong, or something Jason may want to do next.
struct AriadneNotice: Equatable {
    enum Action: Equatable {
        case none
        /// Try this address again.
        case retry(URL)
        /// Reload the page (its web process stopped).
        case reload
        /// Open this address in Jason's own browser instead.
        case openOutside(URL)
        /// Open a link meant for another app, only when Jason clicks Open.
        case openOtherApp(URL)
        /// Show a saved download in Finder.
        case showFile(URL)
        /// Pick a folder (again): the open panel.
        case pickFolder
    }
    let text: String
    var action: Action = .none
    /// A failure belongs to the page that failed: the next page that opens clears it. A finished
    /// download or a link for another app stays until Jason dismisses it.
    var clearsOnNavigation = true

    static func otherApp(_ url: URL) -> AriadneNotice {
        let scheme = url.scheme?.lowercased() ?? "this"
        let kind: String
        switch scheme {
        case "mailto": kind = "This email link opens your mail app."
        case "tel", "facetime", "facetime-audio": kind = "This link starts a call in another app."
        default: kind = "This \(scheme): link opens another app."
        }
        return AriadneNotice(text: kind + " Open it?", action: .openOtherApp(url), clearsOnNavigation: false)
    }
}

/// The browser's page: WebKit in the app (`AriadneWebPage`), a stand-in in tests.
@MainActor protocol AriadnePage: AnyObject {
    /// The view the drawer shows.
    var view: NSView { get }
    var events: AriadnePageEvents? { get set }
    func load(_ url: URL)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    /// The drawer closed: stop sound and video (the page itself stays).
    func pauseMedia()
    /// When the page area shows Silkwire's theme over the page: until its first page paints.
    var loadingCover: AriadneLoadingCover? { get }
}
extension AriadnePage {
    var loadingCover: AriadneLoadingCover? { nil }
}

/// What Ariadne's page area shows before a page paints (Jason, Dec 6: after a fresh launch it was a
/// solid muddy panel until the page painted): Silkwire's theme, Midnight or Parchment, from the first
/// frame; from the page's first paint on, the page itself, in its own colours. The theme is a cover
/// over the page view (`AriadneThemeCover`, drawn by the drawer); nothing of a site is recoloured.
///
/// Where the old colour came from (measured in this process from the window's own pixels, never from
/// a site): WKWebView itself. With no web process yet (the first ~0.1–0.3 s after a launch) its own
/// layer shows WebKit's default colour, #1e1e1e on a dark Mac and white on a light one; then the
/// web process paints its empty first document white, and that stays until the real page paints,
/// seconds on a slow page. After the page commits, WebKit keeps showing that until the page's own
/// first paint.
///
/// The cover comes off at the page's first paint, as the browser can tell it:
/// - `pageColourChanged`: WebKit's `underPageBackgroundColor` changed after the first commit, to a
///   colour that is neither white nor WebKit's own starting colour. WebKit takes it from the page as
///   the page's first paint lands (measured ~10 ms after the pixels). White doesn't count: WebKit's
///   empty first document is white too, and its change can arrive after the commit.
/// - `firstContentfulPaint`: the page's own paint timing (an isolated script; the page can't see it).
///   It arrives a little before the pixels, so the cover waits `afterFirstContentfulPaint`. It's for
///   a white page (or one in WebKit's starting colour), whose colour change says nothing.
/// - `loadFinished`: a page with nothing contentful and the same colour, `afterFinish` after it loads.
/// A page that never arrives keeps the theme, with the notice line saying why. A web process that
/// stops starts again from an empty document, so the cover comes back (`restart`).
@MainActor final class AriadneLoadingCover {
    static let afterFirstContentfulPaint: TimeInterval = 0.1
    static let afterFinish: TimeInterval = 0.5
    /// True while the theme shows over the page.
    private(set) var covering = true
    /// The first page committed since the cover went on: from then on its paint lifts the cover.
    private(set) var committed = false
    /// What lifted the cover last ("page colour", "first contentful paint", "load finished"), for the record.
    private(set) var liftedBy: String?
    private var watchers: [ObjectIdentifier: (Bool) -> Void] = [:]
    private var pending: DispatchWorkItem?
    private var pendingDeadline: Date?

    /// Who draws the cover (each drawer's page area) hears when it goes on or off.
    func watch(_ owner: AnyObject, _ changed: @escaping (Bool) -> Void) { watchers[ObjectIdentifier(owner)] = changed }
    func unwatch(_ owner: AnyObject) { watchers[ObjectIdentifier(owner)] = nil }

    func pageCommitted() { committed = true }
    func pageColourChanged() { if covering, committed { uncover(after: 0, "page colour") } }
    func firstContentfulPaint() { if covering, committed { uncover(after: Self.afterFirstContentfulPaint, "first contentful paint") } }
    func loadFinished() { if covering, committed { uncover(after: Self.afterFinish, "load finished") } }
    /// The web process stopped: the next page starts from an empty document again.
    func restart() {
        pending?.cancel(); pending = nil; pendingDeadline = nil
        committed = false
        liftedBy = nil
        set(true)
    }

    private func uncover(after delay: TimeInterval, _ reason: String) {
        guard delay > 0 else { pending?.cancel(); pending = nil; pendingDeadline = nil; liftedBy = reason; set(false); return }
        // The soonest lift wins: a page that finished loading waits `afterFinish`, but its first
        // contentful paint, a moment later, lifts the cover sooner.
        let deadline = Date().addingTimeInterval(delay)
        if let pendingDeadline, pendingDeadline <= deadline { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil; self.pendingDeadline = nil
            if self.covering, self.committed { self.liftedBy = reason; self.set(false) }
        }
        pending = work; pendingDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private func set(_ value: Bool) {
        guard covering != value else { return }
        covering = value
        for changed in watchers.values { changed(value) }
    }
}

/// What a page tells the browser.
@MainActor protocol AriadnePageEvents: AnyObject {
    func pageChanged(_ state: AriadnePageState)
    /// A new page is showing (its first bytes arrived).
    func pageCommitted()
    func pageNotice(_ notice: AriadneNotice)
}

// MARK: The browser

/// One window's Ariadne: its page (made the first time the drawer opens, kept while it's closed),
/// what the toolbar shows, and the notice line. While a folder is open (Ariadne 2), the drawer shows
/// the folder's own preview page instead; the web page waits behind it, paused.
@MainActor final class AriadneBrowser: ObservableObject, AriadnePageEvents {
    /// What the toolbar shows: the shown page's state.
    @Published private(set) var state = AriadnePageState()
    @Published var notice: AriadneNotice?
    /// The web page (browsing). Never knows a folder's address.
    @Published private(set) var page: (any AriadnePage)?
    /// The open folder, and its preview page (its own website data, its own address).
    @Published private(set) var folder: AriadneFolderSession?
    @Published private(set) var folderPage: (any AriadnePage)?
    /// The page the drawer shows: the folder's while one is open, otherwise the web page.
    var shownPage: (any AriadnePage)? { folder != nil ? folderPage : page }
    private var webState = AriadnePageState()
    private var folderRelay: FolderRelay?
    private var folderRestoreTried = false
    /// Bumped to put the keyboard in the address bar (⌘L, or opening with no page).
    @Published private(set) var addressRequest = 0
    /// The address bar has the keyboard (kept by the drawer view).
    var addressFocused = false
    /// The drawer is showing.
    private(set) var shown = false
    /// Saved pages (the star, ⌘D and the bar), one list for every window.
    let saved: AriadneSavedPages

    private let defaults: UserDefaults
    private let makePage: @MainActor () -> any AriadnePage
    private let makeFolderPage: @MainActor (AriadneFolderSession) -> any AriadnePage
    private let clearWebsiteData: @MainActor () async -> Void
    private let access: AriadneFolderAccess
    /// Opens an address outside Silkwire: Jason's own browser, or another app for its links.
    var openOutside: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Asks Jason for a folder (the Mac's open panel), starting where his last folder was.
    var pickFolder: @MainActor (_ window: NSWindow?, _ startingAt: URL?) async -> URL? = { await AriadneBrowser.askForFolder($0, startingAt: $1) }

    init(defaults: UserDefaults? = nil,
         makePage: (@MainActor () -> any AriadnePage)? = nil,
         makeFolderPage: (@MainActor (AriadneFolderSession) -> any AriadnePage)? = nil,
         access: AriadneFolderAccess? = nil,
         clearWebsiteData: (@MainActor () async -> Void)? = nil) {
        #if SILKWIRE_TEST_HARNESS
        let defaults = defaults ?? Self.testDefaults ?? SilkwireDefaults.store
        #else
        let defaults = defaults ?? SilkwireDefaults.store
        #endif
        self.defaults = defaults
        self.saved = .list(for: defaults)
        #if SILKWIRE_TEST_HARNESS
        // Tests never start WebKit unless a WebKit suite asks: its helpers run outside the test's
        // storage and network limits. Every other test gets an inert page.
        self.makePage = makePage ?? Self.testPageFactory ?? { AriadneInertPage() }
        self.makeFolderPage = makeFolderPage ?? Self.testFolderPageFactory ?? { _ in AriadneInertPage() }
        self.access = access ?? Self.testFolderAccess ?? .system
        self.clearWebsiteData = clearWebsiteData ?? Self.testClearWebsiteData ?? {}
        Self.lastMade = self
        #else
        self.makePage = makePage ?? { AriadneWebPage(dataStore: AriadneWebPage.dataStore()) }
        // Each folder gets a store of its own, forgotten when it closes: never the browsing
        // page's sign-ins, never another folder's data.
        self.makeFolderPage = makeFolderPage ?? { AriadneWebPage(dataStore: .nonPersistent(), folder: $0) }
        self.access = access ?? .system
        self.clearWebsiteData = clearWebsiteData ?? { await AriadneWebPage.clearWebsiteData() }
        #endif
    }
    #if SILKWIRE_TEST_HARNESS
    static var testPageFactory: (@MainActor () -> any AriadnePage)?
    static var testFolderPageFactory: (@MainActor (AriadneFolderSession) -> any AriadnePage)?
    static var testFolderAccess: AriadneFolderAccess?
    static var testClearWebsiteData: (@MainActor () async -> Void)?
    /// The preferences a window's Ariadne uses, for tests that need them kept between processes.
    static var testDefaults: UserDefaults?
    /// The browser a window made last, for tests that open the real window.
    static weak var lastMade: AriadneBrowser?
    #endif

    /// The page Ariadne showed last (http or https), if any.
    var lastPage: URL? {
        guard let text = defaults.string(forKey: Ariadne.lastPageKey), let url = URL(string: text), Ariadne.isWeb(url) else { return nil }
        return url
    }

    /// The drawer opened. The first time, its page is made and the last page reopens; with no last
    /// page the keyboard goes to the address bar.
    func drawerOpened() {
        shown = true
        guard page == nil, folder == nil else { return }
        // A folder that was open when Silkwire quit reopens, only through its bookmark.
        if !folderRestoreTried {
            folderRestoreTried = true
            if let bookmark = defaults.data(forKey: AriadneFolder.bookmarkKey),
               serveFolder(bookmark: bookmark, name: defaults.string(forKey: AriadneFolder.nameKey) ?? "the folder") { return }
        }
        if let last = lastPage { pageForLoading().load(last) } else { addressRequest += 1 }
    }
    /// The drawer closed or another drawer took its place: the pages stay, their sound and video stop.
    func drawerClosed() {
        shown = false
        page?.pauseMedia()
        folderPage?.pauseMedia()
    }

    /// The address bar's Return. True when a page is loading.
    @discardableResult func go(_ typed: String) -> Bool {
        // While a folder is open, its own addresses ("Name/path", as the bar shows them) stay in it.
        if let folder, let folderPage, let url = folderAddress(typed, in: folder) {
            clearPageNotice()
            folderPage.load(url)
            return true
        }
        switch Ariadne.resolve(typed) {
        case .empty: return false
        case .page(let url), .search(let url):
            clearPageNotice()
            // Going to the web leaves the folder: it closes and its access is given back.
            if folder != nil { closeFolder(loadLastPage: false) }
            pageForLoading().load(url)
            return true
        case .otherApp(let url):
            notice = .otherApp(url)
            return false
        case .refused(let why):
            notice = AriadneNotice(text: why)
            return false
        }
    }
    func back() { if state.canGoBack { clearPageNotice(); shownPage?.goBack() } }
    func forward() { if state.canGoForward { clearPageNotice(); shownPage?.goForward() } }
    func reload() { guard let shown = shownPage else { return }; clearPageNotice(); shown.reload() }
    func reloadOrStop() { if state.isLoading { shownPage?.stopLoading() } else { reload() } }
    /// The page in Jason's own browser.
    func openInBrowser() { if Ariadne.isWeb(state.url), let url = state.url { openOutside(url) } }
    func focusAddress() { addressRequest += 1 }
    /// Puts the keyboard in the page (after Return in the address bar). A page made by that Return
    /// isn't in the window yet: the keyboard goes in as soon as the drawer puts it there.
    func focusPage() {
        guard let view = shownPage?.view else { return }
        guard let window = view.window else { pageFocusPending = true; return }
        pageFocusPending = false
        window.makeFirstResponder(view)
    }
    private var pageFocusPending = false
    /// The drawer has put the page's view in a window.
    func pageAttached() {
        guard pageFocusPending else { return }
        // After SwiftUI has finished moving the keyboard out of the address bar.
        DispatchQueue.main.async { [weak self] in self?.focusPage() }
    }
    /// The keyboard is in the page (the web view or a view inside it) in this window.
    func keyboardInPage(_ window: NSWindow?) -> Bool {
        guard let window, let view = shownPage?.view, view.window === window, let responder = window.firstResponder as? NSView else { return false }
        return responder === view || responder.isDescendant(of: view)
    }

    func perform(_ action: AriadneNotice.Action) {
        switch action {
        case .none: break
        case .retry(let url): clearPageNotice(); pageForLoading().load(url)
        case .reload: reload()
        case .openOutside(let url): if Ariadne.isWeb(url) { openOutside(url) }
        case .openOtherApp(let url): notice = nil; openOutside(url)
        case .showFile(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
        case .pickFolder: Task { await chooseFolder(window: shownPage?.view.window ?? NSApp?.keyWindow) }
        }
    }

    /// Forgets every site's cookies, sign-ins and data, the page and its history, and the last page.
    func clearEverything() async {
        page?.stopLoading(); page?.pauseMedia()
        page = nil
        webState = AriadnePageState()
        if folder == nil { state = webState }
        defaults.removeObject(forKey: Ariadne.lastPageKey)
        await clearWebsiteData()
        notice = AriadneNotice(text: "Ariadne's website data is cleared: you're signed out of every site in Ariadne. Safari isn't affected.", clearsOnNavigation: true)
        if shown, folder == nil { addressRequest += 1 }
    }

    private func pageForLoading() -> any AriadnePage {
        if let page { return page }
        let made = makePage()
        made.events = self
        page = made
        return made
    }

    // MARK: Saved pages

    /// The page showing can be saved: a web page, not a folder's preview.
    var canSaveCurrent: Bool { folder == nil && AriadneSavedPages.canSave(state.url) }
    /// The saved page for what's showing, if it's saved.
    var currentSaved: AriadneSavedPage? { folder == nil ? saved.saved(state.url) : nil }

    /// ⌘D (and the empty star): saves the page showing. Saving it again changes nothing.
    @discardableResult func saveCurrentPage() -> AriadneSavedPages.Outcome {
        guard folder == nil else {
            notice = AriadneNotice(text: Self.folderNotSaved)
            return .notWeb
        }
        let outcome = saved.save(title: state.title, url: state.url)
        switch outcome {
        case .saved(let page):
            if !saved.barWanted {
                notice = AriadneNotice(text: "Saved “\(page.title)”. The saved pages bar is hidden: ··· › Show Saved Pages Bar.")
            } else if notice?.clearsOnNavigation == true { notice = nil }
        case .alreadySaved(let page):
            notice = AriadneNotice(text: "“\(page.title)” is already saved.")
        case .notWeb:
            notice = AriadneNotice(text: state.url == nil || Ariadne.display(state.url).isEmpty ? "There's no page to save yet." : "Ariadne saves web pages only (http and https).")
        case .full:
            notice = AriadneNotice(text: "Ariadne keeps up to \(AriadneSavedPages.limit) saved pages. Remove one from the bar (Control-click it) to save this page.")
        }
        return outcome
    }
    static let folderNotSaved = "A folder's pages can't be saved: their address lasts only while the folder is open."

    /// The star: saves the page showing, or takes it off the list when it's saved.
    func toggleCurrentSaved() {
        if let page = currentSaved { saved.remove(page.id) } else { saveCurrentPage() }
    }

    /// One click on the bar: the saved page opens here, and the keyboard goes to it. An open folder
    /// closes first, as for any web address.
    @discardableResult func openSaved(_ page: AriadneSavedPage) -> Bool {
        guard AriadneSavedPages.canSave(page.url) else {
            notice = AriadneNotice(text: Ariadne.refusedNotWeb)
            return false
        }
        clearPageNotice()
        if folder != nil { closeFolder(loadLastPage: false) }
        pageForLoading().load(page.url)
        focusPage()
        return true
    }

    // MARK: The folder preview (Ariadne 2)

    /// ··· › Open Folder…: the Mac's open panel, then the folder Jason picks.
    func chooseFolder(window: NSWindow?) async {
        let start = folder?.folder.deletingLastPathComponent()
        guard let picked = await pickFolder(window, start) else { return }
        openFolder(picked)
    }

    /// Opens a folder Jason picked: its bookmark is made while his pick still grants access, then
    /// it's served. A folder open before closes first.
    func openFolder(_ picked: URL) {
        let bookmark: Data
        do { bookmark = try access.bookmark(picked) } catch {
            notice = AriadneNotice(text: "Ariadne couldn't open “\(picked.lastPathComponent)”. " + error.localizedDescription, clearsOnNavigation: false)
            return
        }
        serveFolder(bookmark: bookmark, name: picked.lastPathComponent)
    }

    /// Serves the folder a bookmark names in a new preview page, holding its access open while
    /// it's served. False, with a notice to pick it again, when the folder can't be reached.
    @discardableResult private func serveFolder(bookmark: Data, name: String) -> Bool {
        closeFolder(loadLastPage: false)
        let opened: (folder: URL, stale: Bool, release: () -> Void)
        do { opened = try access.open(bookmark) } catch { folderLost(name); return false }
        guard let session = AriadneFolderSession(folder: opened.folder, release: opened.release) else { folderLost(name); return false }
        var saved = bookmark
        // An out-of-date bookmark for the same folder is made again while its access is open.
        if opened.stale, let fresh = try? access.bookmark(opened.folder) { saved = fresh }
        defaults.set(saved, forKey: AriadneFolder.bookmarkKey)
        defaults.set(session.name, forKey: AriadneFolder.nameKey)
        displayFolder(session, at: session.address)
        return true
    }

    func openProjectPage(_ path: String, library: ReportLibrary, current: @escaping () throws -> ReportLibrary) throws {
        guard ReportLibrary.isPage(path) else { throw nativeFailure("Choose an HTML page.") }
        _ = try library.read(path)
        let url = try library.withRoot { $0.root }
        guard let session = AriadneFolderSession(folder: url, release: {}) else { throw nativeFailure("Project folder unavailable.") }
        session.projectLibrary = current
        var parts = URLComponents(url: session.address, resolvingAgainstBaseURL: false)!
        parts.path = "/" + path
        guard let address = parts.url else { throw nativeFailure("Invalid page path.") }
        closeFolder(loadLastPage: false)
        displayFolder(session, at: address)
    }

    /// A file link in a room (ProjectFileLink): the file, served from the shared folder that holds it.
    /// `stillShared` is asked again before every file the page loads.
    @discardableResult func openLinkedFile(_ file: ProjectFileLink.Page, stillShared: @escaping () -> Bool) -> Bool {
        let accessed = file.folder.startAccessingSecurityScopedResource()
        guard let session = AriadneFolderSession(folder: file.folder, release: { if accessed { file.folder.stopAccessingSecurityScopedResource() } }),
              session.root == file.root, let address = URL(string: session.origin + file.address) else { return false }
        session.stillShared = stillShared
        closeFolder(loadLastPage: false)
        displayFolder(session, at: address)
        return true
    }

    private func displayFolder(_ session: AriadneFolderSession, at address: URL) {
        page?.pauseMedia()
        let made = makeFolderPage(session)
        if let web = made as? AriadneWebPage { web.folderHandler?.lost = { [weak self, weak session] in
            guard let self, let session, self.folder === session else { return }
            self.closeFolder(loadLastPage: false)
            self.folderLost(session.name)
        } }
        let relay = FolderRelay(browser: self, page: made)
        made.events = relay
        folderRelay = relay
        folder = session
        folderPage = made
        state = AriadnePageState()
        if notice?.clearsOnNavigation == true || notice?.action == .pickFolder { notice = nil }
        made.load(address)
        if shown { pageFocusPending = true; pageAttached() }
    }

    /// Close Folder (also: opening another folder, or going to a web page). The preview page goes,
    /// with its website data; the folder's access is given back and its address stops answering;
    /// the bookmark is forgotten. The web page comes back where it was.
    func closeInvalidProjectPage() {
        if folder?.stillShared?() == false {
            closeFolder(loadLastPage: false)
            notice = AriadneNotice(text: ProjectFileLink.noLongerShared)
            return
        }
        if let current = folder?.projectLibrary, (try? current().withRoot { _ in true }) != true {
            closeFolder(loadLastPage: false)
        }
    }
    func closeFolder() { closeFolder(loadLastPage: true) }
    private func closeFolder(loadLastPage: Bool) {
        guard let session = folder else { return }
        folderPage?.stopLoading(); folderPage?.pauseMedia(); folderPage?.events = nil
        folderRelay = nil
        folderPage = nil
        folder = nil
        session.close()
        defaults.removeObject(forKey: AriadneFolder.bookmarkKey)
        defaults.removeObject(forKey: AriadneFolder.nameKey)
        state = webState
        clearPageNotice()
        if loadLastPage, page == nil {
            if let last = lastPage { pageForLoading().load(last) } else if shown { addressRequest += 1 }
        }
    }

    /// The folder can't be reached any more (moved, renamed, deleted, or access lost): nothing is
    /// served, and Jason is asked to pick it again. Access is never widened to find it.
    private func folderLost(_ name: String) {
        defaults.removeObject(forKey: AriadneFolder.bookmarkKey)
        defaults.removeObject(forKey: AriadneFolder.nameKey)
        notice = AriadneNotice(text: "Ariadne can't open “\(name)” any more: it may have moved, or access to it was lost. Pick it again to keep working on it.",
                               action: .pickFolder, clearsOnNavigation: false)
    }

    /// "Name/path" typed while that folder is open: its address in the folder, if it is one.
    func folderAddress(_ typed: String, in folder: AriadneFolderSession) -> URL? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if folder.owns(URL(string: text)) { return URL(string: text) }
        guard text == folder.name || text.hasPrefix(folder.name + "/") else { return nil }
        var path = String(text.dropFirst(folder.name.count))
        // "?heavy=1" and "#part" stay what they are; only the path is encoded.
        var tail = ""
        if let cut = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { tail = String(path[cut...]); path = String(path[..<cut]) }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "?#;"))
        guard let encoded = (path.isEmpty ? "/" : path).addingPercentEncoding(withAllowedCharacters: allowed),
              // Escapes already in the query ("%26") stay as they are.
              let rest = tail.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.union(CharacterSet(charactersIn: "#%"))) else { return nil }
        return URL(string: folder.origin + encoded + rest)
    }

    /// How an address reads in the bar: a folder's as "Name/path", a web page's in full.
    func display(_ url: URL?) -> String {
        if let folder, let url, folder.owns(url) { return AriadneFolder.display(url, folderName: folder.name) }
        return Ariadne.display(url)
    }

    /// The Mac's open panel for one folder.
    static func askForFolder(_ window: NSWindow?, startingAt: URL?) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Open Folder"
        panel.message = "Ariadne shows this folder’s index.html. Only this folder can be read."
        if let startingAt { panel.directoryURL = startingAt }
        let response: NSApplication.ModalResponse
        if let window { response = await panel.beginSheetModal(for: window) } else { response = panel.runModal() }
        return response == .OK ? panel.url : nil
    }

    fileprivate func folderPageChanged(_ next: AriadnePageState, from sender: AnyObject) {
        guard folder != nil, sender === folderPage else { return }
        if next != state { state = next }
    }
    fileprivate func folderPageCommitted(from sender: AnyObject) {
        guard folder != nil, sender === folderPage else { return }
        clearPageNotice()
    }

    // MARK: AriadnePageEvents
    func pageChanged(_ next: AriadnePageState) {
        webState = next
        if folder == nil, next != state { state = next }
        if Ariadne.isWeb(next.url), let url = next.url, url.user == nil, url.password == nil, defaults.string(forKey: Ariadne.lastPageKey) != url.absoluteString {
            defaults.set(url.absoluteString, forKey: Ariadne.lastPageKey)
        }
    }
    func pageCommitted() { if folder == nil { clearPageNotice() } }
    /// Going somewhere clears a notice about the page that was showing; a saved download or a
    /// link waiting for Open stays until Jason dismisses it.
    private func clearPageNotice() { if notice?.clearsOnNavigation == true { notice = nil } }
    func pageNotice(_ next: AriadneNotice) { notice = next }
}

/// Passes the folder page's news to the browser, tagged with the page it came from, so a closed
/// folder's page can never change what the toolbar shows.
@MainActor private final class FolderRelay: AriadnePageEvents {
    weak var browser: AriadneBrowser?
    weak var page: AnyObject?
    init(browser: AriadneBrowser, page: AnyObject) { self.browser = browser; self.page = page }
    func pageChanged(_ state: AriadnePageState) { if let page { browser?.folderPageChanged(state, from: page) } }
    func pageCommitted() { if let page { browser?.folderPageCommitted(from: page) } }
    func pageNotice(_ notice: AriadneNotice) { browser?.notice = notice }
}

#if SILKWIRE_TEST_HARNESS
/// The page tests get unless they ask for another: a blank view, and nothing loads.
@MainActor final class AriadneInertPage: AriadnePage {
    let view: NSView = NSView()
    weak var events: AriadnePageEvents?
    private(set) var loads: [URL] = []
    func load(_ url: URL) { loads.append(url) }
    func goBack() {}
    func goForward() {}
    func reload() {}
    func stopLoading() {}
    func pauseMedia() {}
}
#endif
