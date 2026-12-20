import Foundation
import AppKit
import WebKit

/// Ariadne's page: Apple's WKWebView, with the browser's rules on where a page may go, what it may
/// open and what it may ask for.
///
/// - Website data (cookies, sign-ins, storage) lives in Ariadne's own store, kept between launches
///   (Jason, Dec 5). Private test sessions get a store that's forgotten when they end.
/// - Links and scripts that ask for a new window open in this page (Ariadne has one page). ⌘-click
///   on a link opens it in Jason's own browser instead.
/// - Links for other apps (mailto:, tel:, zoommtg:…) wait for Jason to click Open. Local files and
///   unknown schemes inside a page are refused.
/// - Downloads ask where to save (the Downloads folder first) with the Mac's own save panel; file
///   uploads use the Mac's own open panel. Camera and microphone requests are refused.
/// - Page alerts, confirmations and prompts show as sheets on the window.
/// - A folder preview page (Ariadne 2) is made for one open folder: it alone knows the folder's
///   `ariadne-folder://` address (through `AriadneFolderHandler`), it has its own website data,
///   forgotten when the folder closes, and it only shows that folder: a link to a website waits
///   for Open in Your Browser. The browsing page never knows a folder's address.
/// - Until its first page paints, the drawer shows Silkwire's theme over it (`AriadneLoadingCover`).
@MainActor final class AriadneWebPage: NSObject, AriadnePage, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let webView: WKWebView
    var view: NSView { webView }
    weak var events: AriadnePageEvents?
    /// Opens an address outside Silkwire (⌘-click on a link).
    var openOutside: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Where a download goes. The app asks with a save panel; a WebKit test answers with a folder.
    var downloadDestination: (_ suggestedName: String, _ window: NSWindow?) async -> URL? = { name, window in await AriadneWebPage.askWhereToSave(name, window: window) }
    private var observations: [NSKeyValueObservation] = []
    private var downloads: [ObjectIdentifier: URL] = [:]
    /// The folder this page previews; nil for the browsing page.
    let folder: AriadneFolderSession?
    /// Serves `folder` to this page only.
    let folderHandler: AriadneFolderHandler?

    // MARK: Website data

    /// Ariadne's website store. Kept between launches in the app; forgotten when the session ends in
    /// a private test session or a diagnostic run, so those never touch Jason's sign-ins.
    static func dataStore(_ environment: WorkspaceEnvironment = .current) -> WKWebsiteDataStore {
        if environment.agentTest || environment.remoteTest || environment.diagnostic { return privateStore }
        return persistentStore
    }
    private static let privateStore = WKWebsiteDataStore.nonPersistent()
    private static let persistentStore = WKWebsiteDataStore(forIdentifier: Ariadne.websiteDataID)
    /// "Clear Website Data…": every kind of data, from every site, in Ariadne's store.
    static func clearWebsiteData(_ environment: WorkspaceEnvironment = .current) async {
        await dataStore(environment).removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    /// A page. With a folder, a folder preview: give it a store of its own (the browser passes a
    /// fresh `.nonPersistent()` one), never the browsing page's.
    init(dataStore: WKWebsiteDataStore, folder: AriadneFolderSession? = nil) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        self.folder = folder
        if let folder {
            let handler = AriadneFolderHandler(session: folder)
            configuration.setURLSchemeHandler(handler, forURLScheme: AriadneFolder.scheme)
            folderHandler = handler
        } else {
            folderHandler = nil
        }
        configuration.applicationNameForUserAgent = Ariadne.applicationNameForUserAgent
        // Pop-ups only from a click, never from a script on its own.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isFraudulentWebsiteWarningEnabled = true
        // Full-screen video plays in its own full-screen window, as in Safari.
        configuration.preferences.isElementFullscreenEnabled = true
        // The page's first contentful paint, for the loading cover. In a content world of its own, so
        // the page can neither see the script nor post to its handler.
        configuration.userContentController.addUserScript(WKUserScript(source: Self.firstPaintScript, injectionTime: .atDocumentStart,
                                                                       forMainFrameOnly: true, in: Self.loadingWorld))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(AriadnePaintRelay(self), contentWorld: Self.loadingWorld, name: Self.firstPaintMessage)
        if folder?.isLinkedFile == true {
            configuration.userContentController.addUserScript(WKUserScript(source: AriadneBlockedFiles.script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.boundaryWorld))
            configuration.userContentController.add(AriadneBoundaryRelay(self), contentWorld: Self.boundaryWorld, name: AriadneBlockedFiles.messageName)
            folderHandler?.blocked = { [weak self] url, why in
                guard let self, let folder = self.folder else { return }
                self.noteBlocked(AriadneFolder.display(url, folderName: folder.name), why)
            }
        }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.setAccessibilityLabel("Ariadne page")
        func watch<Value>(_ path: KeyPath<WKWebView, Value>) {
            observations.append(webView.observe(path, options: [.new]) { [weak self] _, _ in
                // WebKit changes these on the main thread.
                MainActor.assumeIsolated { self?.report() }
            })
        }
        watch(\.title); watch(\.url); watch(\.canGoBack); watch(\.canGoForward)
        watch(\.isLoading); watch(\.estimatedProgress); watch(\.hasOnlySecureContent)
        // WebKit's own colour before any page (#1e1e1e on a dark Mac, white on a light one).
        let blankColour = Self.rgb(webView.underPageBackgroundColor)
        observations.append(webView.observe(\.underPageBackgroundColor, options: [.new]) { [weak self] view, _ in
            MainActor.assumeIsolated {
                // White is also WebKit's empty first document, which can land after the commit, and
                // its own colour is no page's: neither says the page painted.
                let colour = Self.rgb(view.underPageBackgroundColor)
                guard colour != Self.rgb(.white), colour != blankColour else { return }
                self?.cover.pageColourChanged()
            }
        })
    }

    // MARK: Files a linked page was refused

    static let boundaryWorld = WKContentWorld.world(name: "AriadneBoundary")
    private var blocked = AriadneBlockedFiles()
    private func noteBlocked(_ name: String, _ why: String) {
        if blocked.add(name, why) { events?.pageNotice(AriadneNotice(text: blocked.text)) }
    }
    fileprivate func receivedBlocked(_ message: WKScriptMessage) {
        guard message.world == Self.boundaryWorld, message.webView === webView, message.frameInfo.securityOrigin.protocol.lowercased() == AriadneFolder.scheme,
              let name = message.body as? String else { return }
        if name.hasPrefix(AriadneBlockedFiles.linkPrefix) {
            events?.pageNotice(AriadneNotice(text: AriadneBlockedFiles.linkText(String(name.dropFirst(AriadneBlockedFiles.linkPrefix.count)), AriadneBlockedFiles.outside)))
        } else { noteBlocked(name, AriadneBlockedFiles.outside) }
    }

    // MARK: The loading cover

    /// A colour as 8-bit sRGB with alpha, for comparing WebKit's colours exactly.
    nonisolated static func rgb(_ colour: NSColor) -> [Int] {
        guard let c = colour.usingColorSpace(.sRGB) else { return [] }
        return [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent].map { Int(($0 * 255).rounded()) }
    }

    /// The theme over the page until its first page paints.
    let cover = AriadneLoadingCover()
    var loadingCover: AriadneLoadingCover? { cover }
    static let loadingWorld = WKContentWorld.world(name: "AriadneLoading")
    static let firstPaintMessage = "ariadneFirstPaint"
    /// Posts once, when the page's first contentful paint is recorded (already, or later).
    static let firstPaintScript = """
        (() => {
          try {
            new PerformanceObserver((list, observer) => {
              observer.disconnect();
              window.webkit.messageHandlers.\(firstPaintMessage).postMessage("first-contentful-paint");
            }).observe({ type: "paint", buffered: true });
          } catch (error) {}
        })();
        """
    fileprivate func receivedFirstPaint(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.world == Self.loadingWorld, message.webView === webView else { return }
        cover.firstContentfulPaint()
    }

    func load(_ url: URL) { webView.load(URLRequest(url: url)) }
    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }
    func stopLoading() { webView.stopLoading() }
    func pauseMedia() { webView.pauseAllMediaPlayback(completionHandler: nil) }

    private func report() {
        var state = AriadnePageState()
        state.title = webView.title ?? ""
        state.url = webView.url
        state.canGoBack = webView.canGoBack
        state.canGoForward = webView.canGoForward
        state.isLoading = webView.isLoading
        state.progress = webView.estimatedProgress
        state.secure = webView.hasOnlySecureContent
        events?.pageChanged(state)
    }

    // MARK: Where a page may go

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if navigationAction.shouldPerformDownload { decisionHandler(.download); return }
        let mainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        // ⌘-click on a link: Ariadne has no tabs, so the link opens in Jason's own browser.
        // (Not from a file a room linked: a script can make such a click, so that page asks first, below.)
        if mainFrame, folder?.isLinkedFile != true, navigationAction.navigationType == .linkActivated, navigationAction.modifierFlags.contains(.command), Ariadne.isWeb(url) {
            openOutside(url); decisionHandler(.cancel); return
        }
        if let folder {
            // The preview shows its own folder and nothing else.
            if AriadneFolder.isFolderAddress(url) {
                if folder.owns(url), !folder.closed { decisionHandler(.allow) } else {
                    if mainFrame { events?.pageNotice(AriadneNotice(text: "That folder isn't open in Ariadne.")) }
                    decisionHandler(.cancel)
                }
                return
            }
            if mainFrame, Ariadne.isWeb(url) {
                events?.pageNotice(AriadneNotice(text: "This link leaves the folder (\(url.host ?? url.absoluteString)). Open it in your browser?",
                                                 action: .openOutside(url), clearsOnNavigation: false))
                decisionHandler(.cancel)
                return
            }
        }
        switch Ariadne.route(url, mainFrame: mainFrame) {
        case .allow:
            decisionHandler(.allow)
        case .otherApp(let link):
            events?.pageNotice(folder?.isLinkedFile == true ? AriadneNotice(text: "This page tried to open another app (\(link.scheme ?? "")). Pages opened from a room's file link can't.") : .otherApp(link))
            decisionHandler(.cancel)
        case .refuse:
            if folder?.isLinkedFile == true, url.isFileURL { noteBlocked(url.absoluteString, AriadneBlockedFiles.outside) }
            else if mainFrame { events?.pageNotice(AriadneNotice(text: AriadneFolder.isFolderAddress(url) ? Ariadne.refusedFolderAddress : Ariadne.refusedNotWeb)) }
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        if !navigationResponse.canShowMIMEType {
            if let folder, folder.isLinkedFile {
                noteBlocked(navigationResponse.response.url.map { AriadneFolder.display($0, folderName: folder.name) } ?? "That file", "Ariadne can't show this kind of file.")
                decisionHandler(.cancel)
            } else { decisionHandler(.download) }
            return
        }
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"), disposition.lowercased().hasPrefix("attachment") {
            decisionHandler(.download); return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { blocked = AriadneBlockedFiles(); cover.pageCommitted(); events?.pageCommitted(); report() }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { cover.loadFinished(); report() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        cover.restart()
        events?.pageNotice(AriadneNotice(text: "This page stopped working.", action: .reload))
        report()
    }

    /// A page that couldn't open says why, unless the load was only stopped or turned into a download.
    private func failed(_ error: Error) {
        report()
        if let folder, let notice = Self.folderNotice(for: error, folderName: folder.name) { events?.pageNotice(notice); return }
        if let notice = Self.notice(for: error, page: webView.url) { events?.pageNotice(notice) }
    }
    /// A folder page that couldn't open: the path in the folder and why, never the folder's address.
    nonisolated static func folderNotice(for error: Error, folderName: String) -> AriadneNotice? {
        let error = error as NSError
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return nil }
        if error.domain == "WebKitErrorDomain", error.code == 102 || error.code == 204 { return nil }
        guard let failing = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL, AriadneFolder.isFolderAddress(failing) else { return nil }
        return AriadneNotice(text: "Couldn't open " + AriadneFolder.display(failing, folderName: folderName) + ". " + error.localizedDescription)
    }
    /// What Jason sees when a page fails: nothing when the load was only stopped or became a
    /// download; for an http page macOS refused, an offer to open it in his own browser.
    nonisolated static func notice(for error: Error, page: URL?) -> AriadneNotice? {
        let error = error as NSError
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return nil }
        // WebKit: 102 is "frame load interrupted" (a download or a refused link), 204 a plug-in's own load.
        if error.domain == "WebKitErrorDomain", error.code == 102 || error.code == 204 { return nil }
        let failing = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? page
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorAppTransportSecurityRequiresSecureConnection {
            return AriadneNotice(text: "This page isn't secure (http, not https), so Ariadne won't open it.",
                                 action: failing.flatMap { Ariadne.isWeb($0) ? .openOutside($0) : nil } ?? .none)
        }
        let site = failing?.host.map { $0 + ": " } ?? ""
        return AriadneNotice(text: "Couldn't open the page. " + site + error.localizedDescription,
                             action: failing.flatMap { Ariadne.isWeb($0) ? .retry($0) : nil } ?? .none)
    }

    // MARK: Downloads

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        let name = Ariadne.safeFileName(suggestedFilename)
        let window = webView.window
        Task { @MainActor in
            guard let target = await downloadDestination(name, window) else { completionHandler(nil); return }
            // The save panel already asked to replace a file there; WebKit refuses to write over one.
            if FileManager.default.fileExists(atPath: target.path) { try? FileManager.default.trashItem(at: target, resultingItemURL: nil) }
            downloads[ObjectIdentifier(download)] = target
            completionHandler(target)
        }
    }
    func downloadDidFinish(_ download: WKDownload) {
        guard let file = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        events?.pageNotice(AriadneNotice(text: "Saved \(file.lastPathComponent).", action: .showFile(file), clearsOnNavigation: false))
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let file = downloads.removeValue(forKey: ObjectIdentifier(download))
        events?.pageNotice(AriadneNotice(text: "Couldn't save " + (file?.lastPathComponent ?? "the download") + ". " + error.localizedDescription, clearsOnNavigation: false))
    }

    /// The Mac's save panel, starting in Downloads with the site's file name.
    static func askWhereToSave(_ name: String, window: NSWindow?) async -> URL? {
        let panel = NSSavePanel()
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        let response: NSApplication.ModalResponse
        if let window { response = await panel.beginSheetModal(for: window) } else { response = panel.runModal() }
        return response == .OK ? panel.url : nil
    }

    // MARK: What a page may ask for

    /// One page only: a link or a click that asks for a new window opens in this page instead.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            if folder?.isLinkedFile != true, navigationAction.modifierFlags.contains(.command), Ariadne.isWeb(url) { openOutside(url) } else { webView.load(navigationAction.request) }
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        guard let window = webView.window else { completionHandler(); return }
        let alert = Self.alert(message, from: frame)
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window) { _ in completionHandler() }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard let window = webView.window else { completionHandler(false); return }
        let alert = Self.alert(message, from: frame)
        alert.addButton(withTitle: "OK"); alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in completionHandler(response == .alertFirstButtonReturn) }
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        guard let window = webView.window else { completionHandler(nil); return }
        let alert = Self.alert(prompt, from: frame)
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "OK"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil) }
    }
    /// A page's alert names the site it came from, so a page can't pass itself off as Silkwire.
    private static func alert(_ message: String, from frame: WKFrameInfo) -> NSAlert {
        let alert = NSAlert()
        let origin = frame.securityOrigin
        alert.messageText = origin.host.isEmpty ? "This page says" : "\(origin.host) says"
        alert.informativeText = String(message.prefix(2_000))
        return alert
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
        guard let window = webView.window else { completionHandler(nil); return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.beginSheetModal(for: window) { response in completionHandler(response == .OK ? panel.urls : nil) }
    }

    /// Camera and microphone: refused. Ariadne isn't set up to ask for them.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }
}

/// Hands the page's first-paint message to its page without the page's user content controller
/// keeping the page alive.
private final class AriadnePaintRelay: NSObject, WKScriptMessageHandler {
    private weak var page: AriadneWebPage?
    init(_ page: AriadneWebPage) { self.page = page }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { page?.receivedFirstPaint(message) }
    }
}
/// The same for the boundary script's reports.
private final class AriadneBoundaryRelay: NSObject, WKScriptMessageHandler {
    private weak var page: AriadneWebPage?
    init(_ page: AriadneWebPage) { self.page = page }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { page?.receivedBlocked(message) }
    }
}
