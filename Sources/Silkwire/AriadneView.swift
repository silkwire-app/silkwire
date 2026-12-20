import SwiftUI
import AppKit

/// Ariadne as a drawer, the same drawer as Future, Workbench and Alexandria (Panels 1): over the
/// rooms beside the rail, its own remembered width, a drag handle on its left edge, Esc to close.
struct AriadnePanel: View {
    @ObservedObject var browser: AriadneBrowser
    let detailWidth: CGFloat
    var close: () -> Void
    @AppStorage(Ariadne.widthKey, store: SilkwireDefaults.store) private var preferred = Double(Ariadne.defaultWidth)
    @AppStorage("room.width.v1", store: SilkwireDefaults.store) private var roomWidth = Double(SiloLayout.defaultRoomWidth)

    var body: some View {
        let width = Ariadne.width(detailWidth: detailWidth, preferred: CGFloat(preferred), roomWidth: CGFloat(roomWidth))
        AriadneDrawer(browser: browser, close: close)
            .frame(width: width)
            .panelDrawerChrome()
            .panelResize("ariadne", label: "Resize Ariadne", width: width, preferred: $preferred,
                         limits: Ariadne.minimumWidth...Ariadne.maximumWidth)
            .background(PanelEscape(panel: "ariadne") { event in AriadneKeys.handle(event, browser: browser, close: close) })
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                if AgentTestWorkbench.recording { AgentTestWorkbench.drawerFrames["ariadne"] = frame }
            }
            .onAppear { browser.drawerOpened() }
            .onDisappear { browser.drawerClosed() }
    }
}

/// Ariadne's keys while its drawer is open in a window.
/// - Esc: the page gets it while the keyboard is in the page (sites use it to close their own
///   pop-ups and to leave full-screen video). Anywhere else (the address bar, the chat) it closes
///   the drawer, the rule every drawer follows (`PanelKeys.handle`). Defaulted Dec 5; Jason didn't pick.
/// - ⌘L: the address bar, from anywhere in the window.
/// - ⌘R, ⌘[ and ⌘]: Reload, Back and Forward, while the keyboard is in the page or the address bar.
/// - ⌘D: saves the page showing, and ⇧⌘B shows or hides the saved pages bar, also only while the
///   keyboard is in Ariadne (Dec 9; in the chat they're left to the chat).
@MainActor enum AriadneKeys {
    static func handle(_ event: NSEvent, browser: AriadneBrowser, close: () -> Void) -> Bool {
        let inPage = browser.keyboardInPage(event.window)
        if PanelKeys.isEsc(event) {
            if inPage {
                if AgentTestWorkbench.recording { AgentTestWorkbench.events.append("key esc page ariadne") }
                return false
            }
            return PanelKeys.handle(event, panel: "ariadne", close: close)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        guard flags == .command || flags == [.command, .shift], let window = event.window, window.attachedSheet == nil else { return false }
        let inAriadne = inPage || browser.addressFocused
        if flags == [.command, .shift] {
            guard inAriadne, event.charactersIgnoringModifiers?.lowercased() == "b" else { return false }
            browser.saved.setBarWanted(!browser.saved.barWanted)
            return true
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "l": browser.focusAddress(); return true
        case "r" where inAriadne: browser.reload(); return true
        case "[" where inAriadne: browser.back(); return true
        case "]" where inAriadne: browser.forward(); return true
        case "d" where inAriadne: browser.saveCurrentPage(); return true
        default: return false
        }
    }
}

/// The drawer itself: header, toolbar, notice line and the page.
struct AriadneDrawer: View {
    @ObservedObject var browser: AriadneBrowser
    @ObservedObject private var saved: AriadneSavedPages
    var close: () -> Void
    init(browser: AriadneBrowser, close: @escaping () -> Void) {
        self.browser = browser
        self._saved = ObservedObject(wrappedValue: browser.saved)
        self.close = close
    }
    @State private var address = ""
    @FocusState private var addressFocused: Bool
    @State private var confirmingClear = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            toolbar
            if saved.barShown { savedBar }
            progressLine
            if let notice = browser.notice {
                noticeLine(notice)
                Divider()
            }
            ZStack {
                if browser.shownPage != nil {
                    AriadnePageHost(browser: browser)
                        .accessibilityLabel("Web page")
                } else {
                    startView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { address = browser.display(browser.state.url) }
        .onChange(of: browser.state.url) { _, url in if !addressFocused { address = browser.display(url) } }
        .onChange(of: browser.addressRequest) { _, _ in addressFocused = true }
        .onChange(of: addressFocused) { _, focused in
            browser.addressFocused = focused
            // Leaving the bar without pressing Return puts back the page's own address.
            if !focused { address = browser.display(browser.state.url) }
        }
        .confirmationDialog("Clear Ariadne's website data?", isPresented: $confirmingClear) {
            Button("Clear Website Data", role: .destructive) { Task { await browser.clearEverything() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This signs you out of every site in Ariadne and forgets the page it was showing. Saved pages stay. Safari and your other browsers aren't affected.")
        }
    }

    private var subtitle: String {
        if let folder = browser.folder { return browser.state.title.isEmpty ? "Folder: \(folder.name)" : "\(browser.state.title) · \(folder.name)" }
        if !browser.state.title.isEmpty { return browser.state.title }
        if let host = browser.state.url?.host { return host }
        return "Web pages, inside Silkwire"
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Label { Text(Ariadne.name) } icon: { AriadneSpider(height: Ariadne.titleMarkHeight) }.font(.headline)
                Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Spacer()
            Menu {
                Button("Open in Your Browser") { browser.openInBrowser() }.disabled(!Ariadne.isWeb(browser.state.url))
                Button("Copy Link") {
                    guard let url = browser.state.url, Ariadne.isWeb(url) else { return }
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }.disabled(!Ariadne.isWeb(browser.state.url))
                Divider()
                Button(browser.currentSaved == nil ? "Save Page" : "Remove from Saved Pages") { browser.toggleCurrentSaved() }
                    .disabled(!browser.canSaveCurrent)
                Button(saved.barWanted ? "Hide Saved Pages Bar" : "Show Saved Pages Bar") { saved.setBarWanted(!saved.barWanted) }
                Divider()
                Button("Open Folder…") { Task { await browser.chooseFolder(window: NSApp.keyWindow) } }
                if browser.folder != nil { Button("Close Folder") { browser.closeFolder() } }
                Divider()
                Button("Clear Website Data…") { confirmingClear = true }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More").accessibilityLabel("More Ariadne actions")
            Button { close() } label: { Image(systemName: "xmark") }
                .help("Close Ariadne · Esc").accessibilityLabel("Close Ariadne")
                .agentTestMark("ariadne.close")
        }.buttonStyle(.borderless).padding(.horizontal, 14).padding(.vertical, 12)
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            toolButton("chevron.left", label: "Back", help: "Back · ⌘[", enabled: browser.state.canGoBack) { browser.back() }
            toolButton("chevron.right", label: "Forward", help: "Forward · ⌘]", enabled: browser.state.canGoForward) { browser.forward() }
            if browser.state.isLoading {
                toolButton("xmark", label: "Stop loading", help: "Stop loading", enabled: true) { browser.reloadOrStop() }
            } else {
                toolButton("arrow.clockwise", label: "Reload", help: "Reload · ⌘R", enabled: browser.shownPage != nil && browser.state.url != nil) { browser.reload() }
            }
            HStack(spacing: 6) {
                Image(systemName: browser.folder != nil ? "folder" : browser.state.secure && Ariadne.isWeb(browser.state.url) ? "lock.fill" : "magnifyingglass")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).frame(width: 12)
                    .accessibilityLabel(browser.folder != nil ? "Folder" : browser.state.secure && Ariadne.isWeb(browser.state.url) ? "Secure page" : "")
                TextField("Search or type a web address", text: $address)
                    .textFieldStyle(.plain).font(.system(size: 12.5))
                    .focused($addressFocused)
                    .onSubmit {
                        guard browser.go(address) else { return }
                        addressFocused = false
                        browser.focusPage()
                    }
                    .accessibilityLabel("Address")
                    .agentTestMark("ariadne.address")
                saveStar
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(SilkwireTheme.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(addressFocused ? SilkwireTheme.accent.opacity(0.7) : SilkwireTheme.line, lineWidth: 1))
            .padding(.horizontal, 4)
            toolButton("arrow.up.forward.app", label: "Open in your browser", help: "Open this page in your own browser", enabled: Ariadne.isWeb(browser.state.url)) { browser.openInBrowser() }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    /// The star at the end of the address bar: empty for a page that isn't saved (click to save it,
    /// or ⌘D), filled for one that is (click to take it off the list).
    private var saveStar: some View {
        let isSaved = browser.currentSaved != nil
        let help = browser.folder != nil ? Self.folderStarHelp
            : isSaved ? "Remove from saved pages" : browser.canSaveCurrent ? "Save this page · ⌘D" : "Web pages can be saved once one is open"
        return Button { browser.toggleCurrentSaved() } label: {
            Image(systemName: isSaved ? "star.fill" : "star")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isSaved ? AnyShapeStyle(SilkwireTheme.accent) : AnyShapeStyle(.secondary))
                .frame(width: 18, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(!browser.canSaveCurrent)
        .help(help)
        .accessibilityLabel(isSaved ? "Remove from saved pages" : "Save page")
        .agentTestMark("ariadne.star")
    }
    static let folderStarHelp = "A folder's pages can't be saved"

    /// Saved pages, one click each, under the toolbar. Control-click a page for more; Control-click
    /// the bar to hide it.
    private var savedBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(saved.pages.enumerated()), id: \.element.id) { index, page in
                    AriadneSavedChip(page: page, open: { browser.openSaved(page) })
                        .contextMenu {
                            Button("Open") { browser.openSaved(page) }
                            Button("Open in Your Browser") { browser.openOutside(page.url) }
                            Button("Copy Link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(page.url.absoluteString, forType: .string) }
                            Divider()
                            Button("Remove from Saved Pages") { saved.remove(page.id) }
                        }
                        .agentTestMark("ariadne.saved.\(index)")
                }
            }
            .padding(.horizontal, 10)
        }
        .frame(height: 26)
        .padding(.bottom, 4)
        .contextMenu { Button("Hide Saved Pages Bar") { saved.setBarWanted(false) } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Saved pages")
        .agentTestMark("ariadne.savedBar")
    }

    private func toolButton(_ symbol: String, label: String, help: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).frame(width: 26, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).disabled(!enabled)
        .help(help).accessibilityLabel(label)
    }

    /// A thin line under the toolbar while a page loads.
    private var progressLine: some View {
        GeometryReader { geometry in
            Rectangle().fill(SilkwireTheme.accent)
                .frame(width: geometry.size.width * CGFloat(min(max(browser.state.progress, 0.05), 1)))
                .opacity(browser.state.isLoading ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: browser.state.progress)
        }
        .frame(height: 2)
        .background(SilkwireTheme.line.opacity(0.5))
        .accessibilityHidden(true)
    }

    private func noticeLine(_ notice: AriadneNotice) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(SilkwireTheme.attention)
            Text(notice.text).font(.caption).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 6)
            switch notice.action {
            case .none: EmptyView()
            case .retry: Button("Try Again") { browser.perform(notice.action) }
            case .reload: Button("Reload") { browser.perform(notice.action) }
            case .openOutside: Button("Open in Your Browser") { browser.perform(notice.action) }
            case .openOtherApp: Button("Open") { browser.perform(notice.action) }
            case .showFile: Button("Show in Finder") { browser.perform(notice.action) }
            case .pickFolder: Button("Choose Folder…") { browser.perform(notice.action) }
            }
            Button { browser.notice = nil } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                .help("Dismiss").accessibilityLabel("Dismiss notice")
        }
        .buttonStyle(.borderless).font(.caption)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(SilkwireTheme.wash(0.04))
        .agentTestMark("ariadne.notice")
    }

    private var startView: some View {
        VStack(spacing: 10) {
            AriadneSpider(height: Ariadne.startMarkHeight).foregroundStyle(.secondary)
            Text(Ariadne.name).font(.title2)
            Text("Type a web address or a search in the bar above.").foregroundStyle(.secondary)
            Text("Sites you sign in to here stay signed in until you clear them (··· › Clear Website Data). Safari isn't affected.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
            Button("Open Folder…") { Task { await browser.chooseFolder(window: NSApp.keyWindow) } }
                .buttonStyle(.link).font(.caption).padding(.top, 4)
                .help("Show a folder on this Mac, like a site you're building (its index.html)")
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Holds the browser's page view. The page itself belongs to the browser, so closing and reopening
/// the drawer shows the same page, where it was; the view only moves into the new drawer.
struct AriadnePageHost: NSViewRepresentable {
    @ObservedObject var browser: AriadneBrowser

    func makeNSView(context: Context) -> Container {
        let container = Container()
        container.wantsLayer = true
        // The drawer's bottom corners are rounded; the page is clipped to match.
        container.layer?.cornerRadius = PanelDrawer.cornerRadius
        container.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        container.layer?.masksToBounds = true
        return container
    }
    func updateNSView(_ container: Container, context: Context) {
        container.attached = { [weak browser] in browser?.pageAttached() }
        container.show(browser.shownPage?.view, cover: browser.shownPage?.loadingCover)
    }
    static func dismantleNSView(_ container: Container, coordinator: ()) { container.show(nil) }

    final class Container: NSView {
        private weak var shown: NSView?
        /// The theme over the page until it paints (`AriadneLoadingCover`), always above the page.
        let themeCover = AriadneThemeCover()
        private weak var watched: AriadneLoadingCover?
        /// Called once the page's view is in this container and the container is in a window.
        var attached: (() -> Void)?
        func show(_ view: NSView?, cover: AriadneLoadingCover? = nil) {
            if shown !== view, let old = shown, old.superview === self { old.removeFromSuperview() }
            shown = view
            if watched !== cover {
                watched?.unwatch(self)
                watched = cover
                cover?.watch(self) { [weak self] covering in self?.themeCover.isHidden = !covering }
            }
            themeCover.isHidden = view == nil || !(cover?.covering ?? false)
            guard let view else { return }
            if view.superview !== self {
                view.removeFromSuperview()
                view.frame = bounds
                view.autoresizingMask = [.width, .height]
                addSubview(view)
            }
            if subviews.last !== themeCover {
                themeCover.removeFromSuperview()
                themeCover.frame = bounds
                themeCover.autoresizingMask = [.width, .height]
                addSubview(themeCover)
            }
            if window != nil { attached?() }
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, shown?.superview === self { attached?() }
        }
        override func layout() { super.layout(); shown?.frame = bounds; themeCover.frame = bounds }
    }
}

/// The theme over Ariadne's page until it paints: the drawer's own background colour
/// (`SilkwireTheme.reading`, Midnight or Parchment, following a theme switch), clicks and the
/// keyboard going straight through to the page, and nothing for VoiceOver to read.
final class AriadneThemeCover: NSView {
    static let colour: NSColor = ThemePalette.adaptive { $0.reading }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = Self.colour.cgColor }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
}

/// Ariadne's mark: the Silkwire spider from the brand kit, alone, with no thread (Jason, Dec 11:
/// "the larger spider only, with no web strand"). The rail, the title bar and everywhere else that
/// shows it draw the same image through `AriadneSpider`.
///
/// - The spider is the kit's `logo/svg/silkwire-mark-mono-white.svg`, its shapes copied byte for
///   byte (AriadneTests rebuilds the kit file from them and checks its SHA-256). Nothing traced
///   from the PNG, and the legs keep the kit's width. Scaled, never redrawn or thickened.
/// - One color, as a template image: it takes the color of whatever draws it, so it is white on
///   Midnight and black on Parchment, and on the rail it follows the button's tint like the others.
enum AriadneSpiderArt {
    /// The kit file's shapes (its fourth line), unchanged.
    static let kitShapes = ##"<g fill="#ffffff"><path d="M125 110.7L155.3 94.4L178.1 63.2L189.1 45.3L189.1 45.3L176.6 62.1L153.2 92.1L123.2 107.4Z"/><path d="M126.3 113.6L161 116.3L188.4 98.1L198.6 87L198.6 87L187.3 96.5L160.3 113.3L126.6 109.8Z"/><path d="M126.3 118.6L154.1 132L172.4 150.8L178.5 161.4L178.5 161.4L173.9 149.7L156 129.5L127.9 115.2Z"/><path d="M123.9 121.9L155.3 145.8L177.3 178.6L186.8 196.1L186.8 196.1L179 177.7L157.6 143.7L126.2 118.9Z"/><path d="M116.8 107.4L86.8 92.1L63.4 62.1L50.9 45.3L50.9 45.3L61.9 63.2L84.7 94.4L115 110.7Z"/><path d="M113.4 109.8L79.7 113.3L52.7 96.5L41.4 87L41.4 87L51.6 98.1L79 116.3L113.7 113.6Z"/><path d="M112.1 115.2L84 129.5L66.1 149.7L61.5 161.4L61.5 161.4L67.6 150.8L85.9 132L113.7 118.6Z"/><path d="M113.8 118.9L82.4 143.7L61 177.7L53.2 196.1L53.2 196.1L62.7 178.6L84.7 145.8L116.1 121.9Z"/><path d="M121.9 107.4L125.5 108.2L124.5 104.1L124.5 104.1L124.8 107.5L122.3 106.1Z"/><path d="M117.7 106.1L115.2 107.5L115.5 104.1L115.5 104.1L114.5 108.2L118.1 107.4Z"/></g><path d="M120 121.6L120.3 121.6L120.7 121.7L121 121.8L121.3 122L121.6 122.2L121.8 122.5L122 122.7L122.2 123.1L122.4 123.4L122.5 123.8L122.6 124.2L122.6 124.6L122.6 125L122.5 125.4L122.4 125.7L122.2 126.1L122 126.4L121.8 126.7L121.6 127L121.3 127.2L121 127.4L120.7 127.5L120.3 127.6L120 127.6L119.7 127.6L119.3 127.5L119 127.4L118.7 127.2L118.4 127L118.2 126.7L118 126.4L117.8 126.1L117.6 125.7L117.5 125.4L117.4 125L117.4 124.6L117.4 124.2L117.5 123.8L117.6 123.4L117.8 123.1L118 122.7L118.2 122.5L118.4 122.2L118.7 122L119 121.8L119.3 121.7L119.7 121.6Z" fill="#ffffff"/><path d="M120 125L122.2 125.2L124.3 125.8L126.4 126.7L128.4 127.9L130.3 129.5L132 131.4L133.6 133.6L134.9 136L136 138.5L136.8 141.3L137.4 144.1L137.6 146.9L137.6 149.8L137.3 152.6L136.7 155.3L135.7 157.9L134.5 160.3L133 162.4L131.2 164.3L129.3 165.9L127.1 167.2L124.8 168.1L122.4 168.7L120 168.9L117.6 168.7L115.2 168.1L112.9 167.2L110.7 165.9L108.8 164.3L107 162.4L105.5 160.3L104.3 157.9L103.3 155.3L102.7 152.6L102.4 149.8L102.4 146.9L102.6 144.1L103.2 141.3L104 138.5L105.1 136L106.4 133.6L108 131.4L109.7 129.5L111.6 127.9L113.6 126.7L115.7 125.8L117.8 125.2Z" fill="#ffffff"/><path d="M120 104.5L120.9 104.6L121.7 104.9L122.6 105.3L123.4 105.9L124.2 106.6L125 107.5L125.7 108.5L126.3 109.6L126.9 110.8L127.3 112.1L127.7 113.4L127.9 114.7L127.8 116L127.6 117.3L127.3 118.6L126.9 119.8L126.3 120.9L125.6 121.9L124.8 122.7L124 123.5L123 124.1L122 124.5L121 124.8L120 124.8L119 124.8L118 124.5L117 124.1L116 123.5L115.2 122.7L114.4 121.9L113.7 120.9L113.1 119.8L112.7 118.6L112.4 117.3L112.2 116L112.1 114.7L112.3 113.4L112.7 112.1L113.1 110.8L113.7 109.6L114.3 108.5L115 107.5L115.8 106.6L116.6 105.9L117.4 105.3L118.3 104.9L119.1 104.6Z" fill="#ffffff"/>"##
    /// Cropped to exactly the spider: its leftmost and rightmost leg tips (x 41.4 and 198.6) and its
    /// top and bottom leg tips (y 45.3 and 196.1), read from the shapes' own points.
    static let railViewBox = (x: 41.4, y: 45.3, width: 157.2, height: 150.8)
    static var railSVG: String {
        let box = railViewBox
        return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"\(box.x) \(box.y) \(box.width) \(box.height)\" width=\"\(box.width)\" height=\"\(box.height)\">"
            + kitShapes + "</svg>\n"
    }
    /// Decoded once. Nil only if this macOS can't read SVG (then the globe symbol stands in).
    static let railImage: NSImage? = decode(railSVG)

    private static func decode(_ svg: String) -> NSImage? {
        guard let data = svg.data(using: .utf8), let image = NSImage(data: data) else { return nil }
        image.isTemplate = true
        return image
    }
}

/// The spider alone, this many points tall at the kit's own proportions, in the current color.
struct AriadneSpider: View {
    var height: CGFloat
    static func width(height: CGFloat) -> CGFloat { height * AriadneSpiderArt.railViewBox.width / AriadneSpiderArt.railViewBox.height }
    var body: some View {
        Group {
            if let art = AriadneSpiderArt.railImage {
                Image(nsImage: art).renderingMode(.template).resizable().interpolation(.high)
                    .frame(width: Self.width(height: height), height: height)
            } else {
                Image(systemName: "globe").resizable().aspectRatio(contentMode: .fit).frame(width: height, height: height)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The rail button's mark: the spider in the button's icon box.
/// - Drawn as large as Alexandria's columns are tall: on the rail at this commit, their ink is
///   18.0 pt tall in Midnight and in Parchment (measured from the rail as drawn, at 2x), so the
///   spider's 150.8 units are drawn 18 pt tall, 18.8 pt wide. Scaled, never redrawn or thickened.
/// - Centred in the icon box the button already had (22 × 22 pt), so the 58 × 54 button, its label
///   and its spacing don't move. That box's centre is 19.0 pt below the button's top, the same line
///   as the centre of Alexandria's ink (19.0 pt). AriadneTests measures both from the drawn rail.
struct AriadneRailIcon: View {
    /// The icon box, unchanged: the label and spacing below it stay where they were.
    static let size: CGFloat = 22
    /// The spider's drawn height: Alexandria's ink height.
    static let spiderHeight: CGFloat = 18
    static var spiderWidth: CGFloat { AriadneSpider.width(height: spiderHeight) }
    var body: some View {
        AriadneSpider(height: Self.spiderHeight).frame(width: Self.size, height: Self.size)
    }
}


/// One saved page on the bar: its title, one click to open it.
struct AriadneSavedChip: View {
    let page: AriadneSavedPage
    var open: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: open) {
            HStack(spacing: 5) {
                Image(systemName: "globe").font(.system(size: 9.5)).foregroundStyle(.secondary)
                Text(AriadneSavedPages.barLabel(page.title)).lineLimit(1)
            }
            .font(.system(size: 11.5))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(SilkwireTheme.wash(hovering ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(page.title + "\n" + page.url.absoluteString)
        .accessibilityLabel(page.title)
        .accessibilityHint("Opens the saved page in Ariadne")
    }
}
