import AppKit
import Foundation
import SwiftUI
import Vision

// Sidebar fix 1 (Jason's mockup, Dec 3; reviewer Codex): Ari alone at the top of the sidebar, sitting
// on the divider line (the room header's own divider, continued across the sidebar at its height),
// centred at the narrow and the wide sidebar width. No word mark, no web line, no Find field.
// Pictures from the app's own views, in Midnight and Parchment, at 236 pt (narrowest) and 350 pt
// (widest; the split view draws the narrowest as about 256 pt, measured below), with a synthetic library ("Booking app"; never Jason's data). No provider is contacted;
// the usage read is held off. Windows are parked off screen by AgentTestOffscreen and drawn from
// their own views. Checked in the pixels, not only the source:
//   - one divider row runs across the sidebar at the same pixel row as the room header's divider
//   - Ari is drawn above it, centred in the sidebar (within 2 pt), her lowest pixels on the line
//   - OCR: no SILKWIRE, no "Find a Project", no "Find words"; PROJECTS below the line
// Pictures: <theme>-<narrow|wide>-room.png and <theme>-<narrow|wide>-top.png (the sidebar's top, cut out).
// Where: SILKWIRE_SIDEBAR_ARI_SHOTS=<folder>; else, in a sealed run (SILKWIRE_SOURCE_CHECKOUT set),
// <checkout>/output/sidebar-fix-1-shots; else a temporary folder, removed afterwards.

@MainActor private final class SidebarAriShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-sidebar-ari-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class SidebarAriShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct SidebarAriShotsTests {
    /// A flat picture's pixels, read by point (top-left origin) at its scale.
    struct Pixels {
        let image: CGImage, bytes: [UInt8], scale: CGFloat
        init?(_ image: CGImage, scale: CGFloat) {
            guard let data = image.dataProvider?.data as Data? else { return nil }
            self.image = image; self.bytes = [UInt8](data); self.scale = scale
        }
        var width: Int { image.width }
        var height: Int { image.height }
        func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let p = y * image.bytesPerRow + x * (image.bitsPerPixel / 8)
            return (Int(bytes[p]), Int(bytes[p + 1]), Int(bytes[p + 2]))
        }
        func luma(_ x: Int, _ y: Int) -> Double { let c = rgb(x, y); return 0.2126 * Double(c.0) + 0.7152 * Double(c.1) + 0.0722 * Double(c.2) }
        /// The pixel row of a 1 pt horizontal line crossing column `x` (points) between `from` and `to`
        /// (points): the row that stands out most from the rows 4 px above and below it.
        func lineRow(x: CGFloat, from: CGFloat, to: CGFloat) -> (row: Int, contrast: Double) {
            let px = Int(x * scale)
            var best = (row: -1, contrast: 0.0)
            for y in Int(from * scale)..<min(height - 5, Int(to * scale)) where y >= 5 {
                let here = luma(px, y), around = (luma(px, y - 4) + luma(px, y + 4)) / 2
                if abs(here - around) > best.contrast { best = (y, abs(here - around)) }
            }
            return best
        }
    }

    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let environment = ProcessInfo.processInfo.environment
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["NSTextInsertionPointBlinkPeriodOn"] = 1_000_000; arguments["NSTextInsertionPointBlinkPeriodOff"] = 0
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)

        let files = FileManager.default
        let keep: String? = environment["SILKWIRE_SIDEBAR_ARI_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/sidebar-fix-1-shots" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("sidebar-ari-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("SidebarAriShots-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()
        var profile = UserProfile(); profile.preferredName = "Robin"; profile.about = "I run a small bike repair co-op."; profile.shareIntroduction = true
        try AgentBriefing.save(profile)
        TeammateAvatarPictures.folderOverride = root.appendingPathComponent("Teammate Avatars", isDirectory: true)
        TeammateAvatarPictures.shared.forgetCache()
        RemoteOpenClawCatalog.records = []

        var calendar = Calendar.current; calendar.timeZone = .current
        let fixed = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 14, minute: 50))!
        var project = Project(); project.name = "Booking app"; project.participants = ["eve", "claude", "codex", "grok"]; project.autoPlaceholder = false; project.expanded = true
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"; team.roomMembers = ["eve", "claude", "codex", "grok"]
        var ask = Message(author: ReplyScroll.userAuthor, text: "Can the booking form hold a member's slot while they confirm?", state: "sent", createdAt: fixed.addingTimeInterval(-9 * 60))
        ask.unread = nil
        team.messages = [ask, Message(author: "Claude", text: "Yes. The form keeps the slot for ten minutes while the member confirms.", state: "completed", createdAt: fixed.addingTimeInterval(-8 * 60))]
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in SidebarAriShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        store.usageAttemptedForTesting(at: Date())   // no usage read while on screen

        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey); ConversationView.sidebarWidthForScreenshots = nil }

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is SidebarAriShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        /// The view flattened onto its window's background.
        func flatten(_ view: NSView) -> (CGImage, CGFloat)? {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return nil }
            let width = image.width, height = image.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
            var background = SilkwireTheme.windowNSColor.cgColor
            (view.window?.effectiveAppearance ?? view.effectiveAppearance).performAsCurrentDrawingAppearance {
                background = (view.window?.backgroundColor ?? SilkwireTheme.windowNSColor).usingColorSpace(.sRGB)?.cgColor ?? background
            }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let flat = context.makeImage() else { return nil }
            return (flat, CGFloat(width) / view.bounds.width)
        }
        func save(_ image: CGImage, _ name: String) {
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
        }
        func read(_ image: CGImage) -> [(text: String, top: CGFloat)] {
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { o in o.topCandidates(1).first.map { ($0.string, (1 - o.boundingBox.maxY) * CGFloat(image.height)) } }
        }

        var taken: [String] = []
        let themes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name)] = [("midnight", .midnight, .darkAqua), ("parchment", .parchment, .aqua)]
        let roomSize = NSSize(width: 1500, height: 900)
        for theme in themes {
            for (size, width) in [("narrow", CGFloat(236)), ("wide", CGFloat(350))] {
                let label = "\(theme.name) \(size)"
                let appearance = NSAppearance(named: theme.appearance)
                defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
                NSApplication.shared.appearance = appearance
                ConversationView.sidebarWidthForScreenshots = width
                pump(0.6)
                let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.silkwireFixedNow, fixed)))
                host.appearance = appearance
                host.frame = NSRect(origin: .zero, size: roomSize)
                let window = SidebarAriShotWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.appearance = appearance; window.titlebarAppearsTransparent = true
                window.backgroundColor = SilkwireTheme.windowNSColor
                window.contentView = host
                window.orderFront(nil)   // parked off every screen by AgentTestOffscreen
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); pump(0.25) }
                defer { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.2) }
                guard let (flat, scale) = flatten(host), let pixels = Pixels(flat, scale: scale) else { check(false, "\(label): picture drawn"); continue }
                let name = "\(theme.name)-\(size)"
                save(flat, name + "-room"); taken.append(name + "-room")

                // Where the sidebar ends: the first column (from 200 pt) whose pixels down the middle
                // change sharply against the one before, i.e. the split's edge.
                var sidebarEdge: CGFloat = 0
                let midRow = Int(450 * scale)
                for x in Int(200 * scale)..<Int(400 * scale) where abs(pixels.luma(x, midRow) - pixels.luma(x - 2, midRow)) > 6 && sidebarEdge == 0 {
                    // Confirm along the height: an edge, not a card's border. Beta 16 polish: the
                    // Project card's right border (245 pt at the narrow width) also runs the whole
                    // height below the divider, and in Parchment it is dark enough to pass that
                    // test, so the edge must also be there in the band above the divider, where no
                    // card reaches. Mistaking the card for the edge put every later measurement
                    // (divider, Ari's centre, PROJECTS) in the wrong place; the app drew them right.
                    let rows = stride(from: Int(150 * scale), to: Int(850 * scale), by: Int(50 * scale))
                    let band = stride(from: Int(10 * scale), to: Int(80 * scale), by: Int(10 * scale))
                    if rows.filter({ abs(pixels.luma(x, $0) - pixels.luma(x - 2, $0)) > 3 }).count >= 8,
                       band.filter({ abs(pixels.luma(x, $0) - pixels.luma(x - 2, $0)) > 3 }).count >= 5 { sidebarEdge = CGFloat(x) / scale }
                }
                // The sidebar is as wide as asked. (At 236 it drew about 256 until its heading could shorten.)
                check(abs(sidebarEdge - width) <= 3,
                      "\(label): the sidebar is \(String(format: "%.1f", sidebarEdge)) pt wide (asked for \(Int(width)))")
                let sidebarWidth = sidebarEdge > 0 ? sidebarEdge : width

                // One divider: the same pixel row in the sidebar (left of Ari) and the room header.
                // The header's divider first (the only line in that band of the room pane), then the
                // sidebar's, looked for within 15 pt of it (below lies the Project card's own border).
                let inHeader = pixels.lineRow(x: sidebarWidth + 120, from: 30, to: 170)
                let near = CGFloat(inHeader.row) / scale
                let inSidebar = pixels.lineRow(x: 14, from: near - 15, to: near + 15)
                let inSidebarRight = pixels.lineRow(x: sidebarWidth - 14, from: near - 15, to: near + 15)
                print("\(label): divider rows sidebar \(inSidebar.row) / \(inSidebarRight.row), header \(inHeader.row) (px at \(scale)x)")
                check(inSidebar.contrast > 4 && inSidebarRight.contrast > 4 && inHeader.contrast > 4 && abs(inSidebar.row - inHeader.row) <= 1 && abs(inSidebarRight.row - inHeader.row) <= 1,
                      "\(label): the sidebar's line is the room header's divider, continued at the same height (rows \(inSidebar.row), \(inSidebarRight.row) and \(inHeader.row))")
                let lineY = CGFloat(inHeader.row) / scale

                // Ari: pixels above the line that differ from the band's own background.
                let backgroundAt = { (y: Int) in pixels.rgb(Int(4 * scale), y) }
                var minX = Int.max, maxX = -1, minY = Int.max, maxY = -1, inked = 0
                for y in Int(4 * scale)..<(inHeader.row - 1) {
                    let bg = backgroundAt(y)
                    for x in Int(8 * scale)..<Int((sidebarWidth - 8) * scale) {
                        let c = pixels.rgb(x, y)
                        if abs(c.0 - bg.0) + abs(c.1 - bg.1) + abs(c.2 - bg.2) > 60 { inked += 1; minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) }
                    }
                }
                let centre = CGFloat(minX + maxX) / 2 / scale
                print("\(label): Ari \(inked) px, x \(String(format: "%.1f", CGFloat(minX) / scale))–\(String(format: "%.1f", CGFloat(maxX) / scale)), y \(String(format: "%.1f", CGFloat(minY) / scale))–\(String(format: "%.1f", CGFloat(maxY) / scale)) pt; line at \(String(format: "%.1f", lineY)) pt")
                check(inked > 400, "\(label): Ari is drawn at the top of the sidebar (\(inked) px)")
                check(abs(centre - sidebarWidth / 2) <= 2, "\(label): Ari is centred (\(String(format: "%.1f", centre)) pt, half the sidebar is \(String(format: "%.1f", sidebarWidth / 2)))")
                check(lineY - CGFloat(maxY) / scale <= 2.5, "\(label): Ari sits on the line (her lowest pixels \(String(format: "%.1f", lineY - CGFloat(maxY) / scale)) pt above it)")
                check(CGFloat(maxX - minX) / scale < sidebarWidth * 0.6, "\(label): Ari alone: nothing else drawn across the band (no web line, no word mark)")

                // The top of the sidebar, cut out, and its words.
                let topRect = CGRect(x: 0, y: 0, width: (sidebarWidth + 1) * scale, height: (lineY + 60) * scale)
                if let top = flat.cropping(to: topRect) { save(top, name + "-top"); taken.append(name + "-top") }
                guard let sidebarImage = flat.cropping(to: CGRect(x: 0, y: 0, width: sidebarWidth * scale, height: CGFloat(flat.height))) else { continue }
                let words = read(sidebarImage)
                let text = words.map(\.text).joined(separator: " | ")
                check(!text.uppercased().contains("SILKWIRE") && !text.contains("Find a Project") && !text.contains("Find words"), "\(label): no word mark, no Find field, no ⌘F hint (read: \(text.prefix(120)))")
                if let projects = words.first(where: { $0.text.contains("PROJECTS") }) {
                    check(projects.top / scale > lineY, "\(label): PROJECTS starts below the line (\(Int(projects.top / scale)) pt; line \(Int(lineY)) pt)")
                } else { check(false, "\(label): PROJECTS read") }
            }
        }
        NSApplication.shared.appearance = nil
        try (taken.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("pictures.txt"), atomically: true, encoding: .utf8)
        print("Pictures in \(shots.path): \(taken.count)")
        print("SidebarAriShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
