import AppKit
import Foundation
import SwiftUI
import Vision
import AVFoundation
import CoreVideo

// Sidebar fix 2 (Jason's corrections, Dec 4; reviewer Codex), in the app's own views, offscreen
// (AgentTestOffscreen parks every window off screen; no menu is ever shown: the room's right-click
// menu is asked of the view for a synthetic right-click, and the Project's "···" menu is filled the way
// AppKit fills it just before showing it, then its item is pressed through the menu).
// Synthetic library: "Booking app" (Room A "Collaboration", open; Room B "Pricing page") and
// "Bike co-op", each with its own brief. Never Jason's data; no provider is contacted.
//   Pictures: Midnight and Parchment, narrow (asked 236, drawn about 256) and wide (350), with
//     Reduce Motion on, so Ari stands still and centred. Checked in the pixels: Ari on the divider,
//     the top bar holds only the search field (no "…⌄", no pin), and the line before the Alexandria
//     column runs to the window's top.
//   Room commands: right-click Room B with Room A open: Rename, Archive room, Export Markdown,
//     Delete permanently, and no Install in Staging (Jason, Dec 3 addendum). Export writes Room B;
//     Delete asks first and names Room B; Rename and Archive act on Room B.
//   Project Brief from Bike co-op's "···" with a Booking app room open: Bike co-op's brief, to read;
//     the room stays open and no editor opens.
//   Walking: Reduce Motion off. A clip in Midnight and one in Parchment, each of two walks of different
//     lengths and the turns between them (planned in this test; random in the app), every frame traced:
//     she faces the way she moves and turns in place. Ari turn fix (Jason, Dec 3): the turn is 7834c6b's,
//     instant and whole: never drawn part-way round or squeezed, in the trace and in the pixels. Then the sidebar is dragged narrower and wider mid-walk: she stays inside it,
//     in the trace and in the pixels. Then Reduce Motion on: she stands still, centred.
// Where: SILKWIRE_SIDEBAR_FIX2_SHOTS=<folder>; else, in a sealed run (SILKWIRE_SOURCE_CHECKOUT set),
// <checkout>/output/sidebar-fix-2-shots; else a temporary folder, removed afterwards.

@MainActor private final class FixTwoShotsTransport: NativeAgentTransport {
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

private final class FixTwoShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct SidebarFixTwoShotsTests {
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
        let keep: String? = environment["SILKWIRE_SIDEBAR_FIX2_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/sidebar-fix-2-shots" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("sidebar-fix2-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("SidebarFixTwoShots-" + UUID().uuidString)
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
        project.brief = "Booking app brief: members hold a slot for ten minutes while they confirm."
        var bikes = Project(); bikes.name = "Bike co-op"; bikes.participants = ["claude"]; bikes.autoPlaceholder = false; bikes.expanded = false
        bikes.brief = "Bike co-op brief: repair nights are on Tuesdays, parts at cost."
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"; team.roomMembers = ["eve", "claude", "codex", "grok"]
        var pricing = Conversation(); pricing.projectID = project.id; pricing.title = "Pricing page"; pricing.roomMembers = ["claude"]
        pricing.messages = [Message(author: "Claude", text: "Room B: the monthly plan is the default.", state: "completed", createdAt: fixed.addingTimeInterval(-30 * 60))]
        var volunteers = Conversation(); volunteers.projectID = bikes.id; volunteers.title = "Volunteers"; volunteers.roomMembers = ["claude"]
        var ask = Message(author: ReplyScroll.userAuthor, text: "Can the booking form hold a member's slot while they confirm?", state: "sent", createdAt: fixed.addingTimeInterval(-9 * 60))
        ask.unread = nil
        team.messages = [ask, Message(author: "Claude", text: "Yes. The form keeps the slot for ten minutes while the member confirms.", state: "completed", createdAt: fixed.addingTimeInterval(-8 * 60))]
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, pricing, volunteers], projects: [project, bikes], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in FixTwoShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        store.usageAttemptedForTesting(at: Date())   // no usage read while on screen

        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer {
            defaults.set(savedTheme, forKey: ThemeChoice.storageKey); ConversationView.sidebarWidthForScreenshots = nil
            AriDividerStroll.trace = nil; AriDividerStroll.walksWhileInactive = false; AriDividerStroll.plannedWalks = []; AriDividerStroll.plannedRest = nil
            ConversationStore.exportDestinationForTesting = nil
        }

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is FixTwoShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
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

        /// Words read with their boxes, in points from the top left.
        func readBoxes(_ image: CGImage, scale: CGFloat) -> [(text: String, box: CGRect)] {
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let w = CGFloat(image.width), h = CGFloat(image.height)
            return (request.results ?? []).compactMap { o in o.topCandidates(1).first.map { candidate in
                let b = o.boundingBox
                return (candidate.string, CGRect(x: b.minX * w / scale, y: (1 - b.maxY) * h / scale, width: b.width * w / scale, height: b.height * h / scale))
            } }
        }
        /// A region of the view (points, top-left origin) flattened onto the window's background.
        func capture(_ view: NSView, _ rect: CGRect) -> CGImage? {
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
            view.cacheDisplay(in: rect, to: bitmap)
            guard let image = bitmap.cgImage else { return nil }
            let width = image.width - image.width % 2, height = image.height - image.height % 2
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
            var background = SilkwireTheme.windowNSColor.cgColor
            (view.window?.effectiveAppearance ?? view.effectiveAppearance).performAsCurrentDrawingAppearance {
                background = (view.window?.backgroundColor ?? SilkwireTheme.windowNSColor).usingColorSpace(.sRGB)?.cgColor ?? background
            }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: CGFloat(height - image.height), width: CGFloat(image.width), height: CGFloat(image.height)))
            return context.makeImage()
        }
        func allViews(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(allViews) }
        func f1(_ value: CGFloat) -> String { String(format: "%.1f", value) }

        let themes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name)] = [("midnight", .midnight, .darkAqua), ("parchment", .parchment, .aqua)]
        let roomSize = NSSize(width: 1500, height: 900)
        /// The app's window, parked off screen. `width` fixes the sidebar for pictures; nil leaves it to
        /// the split view (236–350 pt), so it can be dragged.
        func openWindow(_ theme: (name: String, choice: ThemeChoice, appearance: NSAppearance.Name), sidebar width: CGFloat?) -> (FixTwoShotWindow, NSHostingView<AnyView>) {
            let appearance = NSAppearance(named: theme.appearance)
            defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            ConversationView.sidebarWidthForScreenshots = width
            pump(0.4)
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.silkwireFixedNow, fixed)))
            host.appearance = appearance
            host.frame = NSRect(origin: .zero, size: roomSize)
            let window = FixTwoShotWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.titlebarAppearsTransparent = true
            window.backgroundColor = SilkwireTheme.windowNSColor
            window.contentView = host
            window.orderFront(nil)   // parked off every screen by AgentTestOffscreen
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); pump(0.25) }
            return (window, host)
        }
        func close(_ window: NSWindow) { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.2) }
        /// Luma averaged over a few rows, so Parchment's paper grain doesn't read as a line.
        func smooth(_ pixels: Pixels, _ x: Int, _ y: Int) -> Double { (0..<6).map { pixels.luma(x, min(pixels.height - 1, y + $0)) }.reduce(0, +) / 6 }
        /// A vertical line at column `x` across rows `y`...`y + 6`: it stands out from columns 4 px either side.
        func vertical(_ pixels: Pixels, _ x: Int, _ y: Int) -> Bool {
            let here = smooth(pixels, x, y)
            return abs(here - smooth(pixels, x - 4, y)) > 2 && abs(here - smooth(pixels, x + 4, y)) > 2
        }
        /// Where the sidebar ends: the column (from 200 pt) with a line down the title-bar strip, where
        /// nothing but the split's edge crosses (the Projects' cards start lower down).
        func sidebarEdge(_ pixels: Pixels, scale: CGFloat) -> CGFloat {
            let rows = Array(stride(from: Int(8 * scale), to: Int(36 * scale), by: 6))
            let need = rows.count - 1
            for x in Int(200 * scale)..<Int(400 * scale) {
                var hits = 0
                for y in rows where vertical(pixels, x, y) { hits += 1 }
                if hits >= need { return CGFloat(x) / scale }
            }
            return 0
        }
        /// Ari's inked pixels above the line, in a band `from`–`to` (points across) of the picture.
        func ari(_ pixels: Pixels, lineRow: Int, from: CGFloat, to: CGFloat, backgroundX: CGFloat) -> (count: Int, minX: CGFloat, maxX: CGFloat, maxY: CGFloat) {
            var minX = Int.max, maxX = -1, maxY = -1, inked = 0
            let scale = pixels.scale
            for y in Int(4 * scale)..<max(Int(4 * scale) + 1, lineRow - 1) {
                let bg = pixels.rgb(Int(backgroundX * scale), y)
                for x in max(0, Int(from * scale))..<min(pixels.width, Int(to * scale)) {
                    let c = pixels.rgb(x, y)
                    if abs(c.0 - bg.0) + abs(c.1 - bg.1) + abs(c.2 - bg.2) > 60 { inked += 1; minX = min(minX, x); maxX = max(maxX, x); maxY = max(maxY, y) }
                }
            }
            return (inked, CGFloat(minX) / scale, CGFloat(maxX) / scale, CGFloat(maxY) / scale)
        }

        // MARK: Pictures, top bar and rail border
        var taken: [String] = []
        var lineY: CGFloat = 103
        for theme in themes {
            for (size, width) in [("narrow", CGFloat(236)), ("wide", CGFloat(350))] {
                let label = "\(theme.name) \(size)"
                let (window, host) = openWindow(theme, sidebar: width)
                defer { close(window) }
                guard let (flat, scale) = flatten(host), let pixels = Pixels(flat, scale: scale) else { check(false, "\(label): picture drawn"); continue }
                let name = "\(theme.name)-\(size)"
                save(flat, name + "-room"); taken.append(name + "-room")
                let edge = sidebarEdge(pixels, scale: scale)
                let sidebarWidth = edge > 0 ? edge : width
                check(width == 236 ? (edge >= 230 && edge <= 262) : abs(edge - width) <= 3, "\(label): the sidebar is \(f1(edge)) pt wide (asked for \(Int(width)))")

                // Ari on the divider (Reduce Motion is on here: still and centred).
                let inHeader = pixels.lineRow(x: sidebarWidth + 120, from: 30, to: 170)
                let near = CGFloat(inHeader.row) / scale
                let inSidebar = pixels.lineRow(x: 4, from: near - 15, to: near + 15)
                check(inHeader.contrast > 4 && inSidebar.contrast > 4 && abs(inSidebar.row - inHeader.row) <= 1, "\(label): the sidebar's divider continues the room header's (rows \(inSidebar.row) and \(inHeader.row))")
                lineY = near
                let mark = ari(pixels, lineRow: inHeader.row, from: 2, to: sidebarWidth - 2, backgroundX: 1)
                check(mark.count > 400 && lineY - mark.maxY <= 2.5, "\(label): Ari is on the divider (\(mark.count) px, lowest \(f1(lineY - mark.maxY)) pt above the line)")
                check(abs((mark.minX + mark.maxX) / 2 - sidebarWidth / 2) <= 2, "\(label): under Reduce Motion she stands still, centred (\(f1((mark.minX + mark.maxX) / 2)) of \(f1(sidebarWidth)))")
                check(mark.maxX - mark.minX < sidebarWidth * 0.6, "\(label): no second line under her and no word mark: only Ari across the band")

                // The rail: its left border, found halfway down, then followed to the window's top.
                // Where the rail's border should be (its fixed width from the window's right), then the
                // column there with a line down the middle of the window.
                let expected = Int((roomSize.width - WorkbenchLayout.railWidth) * scale)
                let middle = stride(from: Int(420 * scale), to: Int(860 * scale), by: 20)
                let railX = (expected - 6...expected + 6).max { a, b in middle.filter { vertical(pixels, a, $0) }.count < middle.filter { vertical(pixels, b, $0) }.count } ?? -1
                func lineAt(_ y: Int) -> Bool { (railX - 1...railX + 1).contains { vertical(pixels, $0, y) } }
                let titleStrip = stride(from: Int(1 * scale), to: Int(34 * scale), by: 4).map(lineAt)
                let below = stride(from: Int(40 * scale), to: Int((roomSize.height - 8) * scale), by: 14).map(lineAt)
                check(railX > 0 && titleStrip.allSatisfy { $0 } && Double(below.filter { $0 }.count) >= Double(below.count) * 0.97,
                      "\(label): the border before the Alexandria column runs unbroken to the window's top (x \(f1(CGFloat(railX) / scale)) pt; title strip \(titleStrip.filter { $0 }.count)/\(titleStrip.count) rows, below \(below.filter { $0 }.count)/\(below.count))")
                if railX > 0, let corner = flat.cropping(to: CGRect(x: CGFloat(railX) - 420 * scale, y: 0, width: 420 * scale + (roomSize.width * scale - CGFloat(railX)), height: (lineY + 50) * scale)) {
                    save(corner, name + "-topbar"); taken.append(name + "-topbar")
                }

                // The top bar: only the search field is drawn in it (no "…⌄" menu, no pin).
                let rowTop = lineY - SiloLayout.headerVerticalPadding - SiloLayout.headerRowHeight, rowBottom = lineY - SiloLayout.headerVerticalPadding
                var inkMin = CGFloat.greatestFiniteMagnitude, inkMax: CGFloat = -1
                for y in stride(from: Int((rowTop + 3) * scale), to: Int((rowBottom - 3) * scale), by: 2) {
                    let bg = pixels.rgb(Int((sidebarWidth + 30) * scale), y)
                    for x in Int((sidebarWidth + 30) * scale)..<max(Int((sidebarWidth + 31) * scale), railX - Int(6 * scale)) {
                        let c = pixels.rgb(x, y)
                        if abs(c.0 - bg.0) + abs(c.1 - bg.1) + abs(c.2 - bg.2) > 60 { inkMin = min(inkMin, CGFloat(x) / scale); inkMax = max(inkMax, CGFloat(x) / scale) }
                    }
                }
                let barWords = flat.cropping(to: CGRect(x: (sidebarWidth + 20) * scale, y: rowTop * scale, width: CGFloat(railX) - (sidebarWidth + 20) * scale, height: SiloLayout.headerRowHeight * scale)).map { read($0).map(\.text) } ?? []
                check(inkMax > 0 && inkMax - inkMin <= 304 && barWords.count == 1 && barWords[0].contains("Search rooms"),
                      "\(label): the top bar holds only the search field: drawn \(f1(inkMin))–\(f1(inkMax)) pt (\(f1(inkMax - inkMin)) wide; the field is at most 300), read \(barWords)")
                let popups = allViews(window.contentView!).compactMap { $0 as? NSPopUpButton }.map { $0.convert($0.bounds, to: nil) }
                check(!popups.isEmpty && popups.allSatisfy { $0.maxX <= sidebarWidth + 1 }, "\(label): no menu button outside the sidebar (\(popups.count) menu buttons, all Projects' \"···\")")

                let topRect = CGRect(x: 0, y: 0, width: (sidebarWidth + 1) * scale, height: (lineY + 60) * scale)
                if let top = flat.cropping(to: topRect) { save(top, name + "-top"); taken.append(name + "-top") }
            }
        }

        // MARK: Room commands and Project Brief, in the app (Midnight, wide)
        print("== Room commands (Room A open, Room B right-clicked)")
        let roomA = store.conversation.id
        guard let roomB = store.conversations.first(where: { $0.title == "Pricing page" })?.id else { throw nativeFailure("Room B missing") }
        check(store.conversation.title == "Collaboration", "Room A (Collaboration) is open")
        do {
            let (window, host) = openWindow(themes[0], sidebar: 350)
            defer { close(window) }
            guard let (flat, scale) = flatten(host) else { throw nativeFailure("no picture") }
            let words = readBoxes(flat, scale: scale)
            guard let rowB = words.first(where: { $0.text.contains("Pricing page") && $0.box.minX < 350 }) else { throw nativeFailure("Room B's row not read") }
            func rightClickRoomB() -> NSMenu? {
                let windowPoint = NSPoint(x: rowB.box.midX, y: host.bounds.height - rowB.box.midY)
                guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: windowPoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return nil }
                var view = window.contentView?.hitTest(windowPoint)
                while let v = view { if let menu = v.menu(for: event) { return menu }; view = v.superview }
                return nil
            }
            func choose(_ menu: NSMenu?, _ title: String) -> Bool {
                guard let menu, case let index = menu.indexOfItem(withTitle: title), index >= 0, menu.items[index].isEnabled else { return false }
                menu.performActionForItem(at: index); pump(0.6); return true
            }
            func sheetText() -> String {
                guard let sheet = window.attachedSheet, let content = sheet.contentView else { return "" }
                let fields = allViews(content).compactMap { ($0 as? NSTextField)?.stringValue }
                let ocr = flatten(content).map { read($0.0).map(\.text) } ?? []
                return (fields + ocr).joined(separator: " | ")
            }
            /// Presses a button in the open sheet by its title (AppKit alerts).
            func pressInSheet(_ title: String) -> Bool {
                guard let sheet = window.attachedSheet, let content = sheet.contentView,
                      let button = allViews(content).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else { return false }
                button.performClick(nil); pump(0.6); return true
            }
            /// Presses Return in the open sheet: its default button (a SwiftUI sheet's buttons aren't AppKit's).
            func pressReturnInSheet() -> Bool {
                guard let sheet = window.attachedSheet, let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                      windowNumber: sheet.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else { return false }
                guard sheet.performKeyEquivalent(with: key) else { return false }
                pump(0.6); return true
            }
            let menu = rightClickRoomB()
            let titles = menu?.items.map { $0.isSeparatorItem ? "—" : $0.title } ?? []
            check(titles == ["Rename…", "Archive room", "Export Markdown…", "—", "Delete permanently…"], "right-click Room B: \(titles)")
            check(!titles.contains { $0.contains("Install in Staging") }, "no Install in Staging on the room (Jason, Dec 3 addendum: the entry is gone)")

            let exports = base.appendingPathComponent("Exports"); try files.createDirectory(at: exports, withIntermediateDirectories: true)
            var suggested: [String] = []
            ConversationStore.exportDestinationForTesting = { name in suggested.append(name); return exports.appendingPathComponent(name) }
            check(choose(rightClickRoomB(), "Export Markdown…"), "Export Markdown… chosen on Room B")
            let exported = (try? String(contentsOf: exports.appendingPathComponent("Pricing page.md"), encoding: .utf8)) ?? ""
            check(suggested == ["Pricing page.md"] && exported.hasPrefix("# Pricing page") && exported.contains("Room B: the monthly plan is the default.") && !exported.contains("ten minutes"),
                  "with Room A open, Export on Room B writes Room B's file (\(suggested), \(exported.count) characters)")
            check(store.conversation.id == roomA, "Room A is still open after exporting Room B")

            check(choose(rightClickRoomB(), "Delete permanently…"), "Delete permanently… chosen on Room B")
            let deleteText = sheetText()
            check(deleteText.contains("Permanently delete “Pricing page”?") && store.savedConversation(roomB) != nil,
                  "Delete permanently still asks first, naming Room B, and nothing is deleted yet (\(deleteText.prefix(140)))")
            check(pressInSheet("Cancel") && window.attachedSheet == nil && store.savedConversation(roomB) != nil && store.conversation.id == roomA, "Cancel keeps Room B; Room A stays open")

            check(choose(rightClickRoomB(), "Rename…"), "Rename… chosen on Room B")
            let renameText = sheetText()
            check(renameText.contains("Rename room") && renameText.contains("Pricing page"), "Rename asks for Room B's new name, starting from its own (\(renameText.prefix(100)))")
            _ = pressInSheet("Cancel")
            check(window.attachedSheet == nil && store.savedConversation(roomB)?.title == "Pricing page", "Rename cancelled: Room B keeps its name")

            check(choose(rightClickRoomB(), "Archive room") && store.savedConversation(roomB)?.archived == true && store.savedConversation(roomA)?.archived != true && store.conversation.id == roomA,
                  "Archive room on Room B archives Room B, not the open Room A")
            _ = store.archiveConversation(roomB, archived: false); pump(0.4)

            // Project Brief from the other Project's "···", with a Booking app room open.
            print("== Project Brief")
            let projectMenus = allViews(window.contentView!).compactMap { $0 as? NSPopUpButton }
            guard let bikesRow = readBoxes(flatten(host)!.0, scale: scale).first(where: { $0.text.contains("Bike co-op") }),
                  let bikesMenu = projectMenus.first(where: { abs((host.bounds.height - $0.convert($0.bounds, to: nil).midY) - bikesRow.box.midY) < 12 }), let menu = bikesMenu.menu,
                  let coordinator = menu.delegate as? NSObject else { throw nativeFailure("Bike co-op's \"···\" not found") }
            // What AppKit does just before it shows the menu: SwiftUI fills it here. Nothing is shown.
            coordinator.perform(NSSelectorFromString("popUpButtonCell:willShowMenu:"), with: bikesMenu.cell, with: menu)
            let projectTitles = menu.items.filter { !$0.title.isEmpty }.map(\.title)
            // Sidebar build (item 6): the Project's name is renameable from its menu.
            check(projectTitles == ["New room", "Rename…", "Project Brief", "Edit Project…"], "Bike co-op's \"···\": \(projectTitles)")
            check(choose(menu, "Project Brief"), "Project Brief chosen in Bike co-op's \"···\"")
            menu.delegate?.menuDidClose?(menu)
            let briefText = sheetText()
            check(briefText.contains("Bike co-op brief: repair nights are on Tuesdays") && !briefText.contains("Booking app brief") && briefText.contains("Bike co-op"),
                  "it shows Bike co-op's brief (\(briefText.prefix(160)))")
            check(store.conversation.id == roomA, "Room A is still open: reading the brief switched no room")
            if let sheet = window.attachedSheet, let content = sheet.contentView {
                let editable = allViews(content).compactMap { $0 as? NSTextField }.filter(\.isEditable)
                check(editable.isEmpty && !briefText.contains("Save") && briefText.contains("Done"), "it opens to read, not the Project editor (no fields to edit, no Save)")
                if let (picture, _) = flatten(content) { save(picture, "midnight-project-brief"); taken.append("midnight-project-brief") }
            } else { check(false, "the brief opened in a sheet") }
            check(pressReturnInSheet() && window.attachedSheet == nil && store.conversation.id == roomA, "Done (its default button, Return) closes it; Room A still open")
        }

        // MARK: Walking (Reduce Motion off)
        print("== Ari walks")
        store.setReduceMotion(false)
        AriDividerStroll.walksWhileInactive = true
        var samples: [AriDividerStroll.Sample] = []
        AriDividerStroll.trace = { samples.append($0) }
        let markLayout = AriMarkLayout(kind: .strand, finish: .midnight, violet: true, small: true)
        let inset = AriSidebar.strollInset(mark: markLayout), margin = CGFloat(AriDividerStroll.margin)
        let strideLength = AriDividerStroll.strideLength(model: markLayout.model, scale: Double(AriSidebar.ariWidth / (markLayout.model.right - markLayout.model.left)))
        print("stride \(f1(CGFloat(strideLength))) pt every \(AriSidebar.strollCadence) s")
        /// Moving samples where she faced against her motion, and samples drawn part-way round.
        func faults(_ trace: [AriDividerStroll.Sample]) -> (moving: Int, moonwalks: Int, partway: Int) {
            var moving = 0, moonwalks = 0
            for (a, b) in zip(trace, trace.dropFirst()) where !b.still && abs(b.position - a.position) > 1e-9 {
                moving += 1
                if (b.position > a.position) != (b.facing > 0) { moonwalks += 1 }
            }
            return (moving, moonwalks, trace.filter { abs(abs($0.facing) - 1) > 1e-9 }.count)
        }
        /// Her turns in the trace: when the first frame facing the new way was drawn, the time since the
        /// last frame facing the old way (her rest: her clock is paused while she rests, so nothing is
        /// drawn then), whether she moved across that change, and how long after it her first step came.
        func turns(_ trace: [AriDividerStroll.Sample]) -> [(at: Double, gap: Double, moved: Bool, firstStep: Double?)] {
            var result: [(at: Double, gap: Double, moved: Bool, firstStep: Double?)] = []
            for (i, (a, b)) in zip(trace, trace.dropFirst()).enumerated() where (a.facing > 0) != (b.facing > 0) {
                let step = trace[(i + 1)...].indices.dropFirst().first { abs(trace[$0].position - trace[$0 - 1].position) > 1e-9 }
                result.append((b.time, b.time - a.time, abs(b.position - a.position) > 1e-9, step.map { trace[$0].time - b.time }))
            }
            return result
        }
        /// Her walks in the trace: runs of movement, and how far each went (share of her travel).
        func walks(_ trace: [AriDividerStroll.Sample]) -> [Double] {
            var result: [Double] = [], start: Double?, lastMove = 0.0, from = 0.0, to = 0.0
            for (a, b) in zip(trace, trace.dropFirst()) {
                if abs(b.position - a.position) > 1e-9 {
                    if start == nil || b.time - lastMove > 0.5 { if start != nil { result.append(abs(to - from)) }; start = a.time; from = a.position }
                    lastMove = b.time; to = b.position
                }
            }
            if start != nil { result.append(abs(to - from)) }
            return result
        }
        /// True once her planned walks are all done and she has been settled for a second.
        func done(_ trace: [AriDividerStroll.Sample], walks count: Int) -> Bool {
            guard AriDividerStroll.plannedWalks.isEmpty, walks(trace).count >= count, let last = trace.last else { return false }
            let moved = zip(trace, trace.dropFirst()).filter { abs($0.1.position - $0.0.position) > 1e-9 }.last?.1.time ?? last.time
            return Date.timeIntervalSinceReferenceDate - moved > 1.0
        }
        func stack(_ images: [CGImage]) -> CGImage? {
            guard let first = images.first, let context = CGContext(data: nil, width: first.width, height: first.height * images.count, bitsPerComponent: 8, bytesPerRow: first.width * 4,
                                                                   space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
            for (i, image) in images.enumerated() { context.draw(image, in: CGRect(x: 0, y: (images.count - 1 - i) * first.height, width: first.width, height: first.height)) }
            return context.makeImage()
        }
        for theme in themes {
            // A clip in each theme: she starts in the middle facing left (as drawn); she turns round and
            // walks right a little, then turns again and walks left a long way. Wide sidebar.
            print("== Clip, \(theme.name)")
            samples = []
            AriDividerStroll.plannedWalks = [0.3, -0.75]; AriDividerStroll.plannedRest = 1.2
            // She waits while the window opens (offscreen the app is never active), so the clip has her
            // first turn too; recording starts as she's allowed to walk.
            AriDividerStroll.walksWhileInactive = false
            let (window, host) = openWindow(theme, sidebar: 350)
            defer { close(window) }
            AriDividerStroll.walksWhileInactive = true
            let scale = window.backingScaleFactor
            var frames: [(time: Double, image: CGImage)] = []
            let band = CGRect(x: 0, y: lineY - 40, width: 350, height: 52)
            let start = Date(), startRef = Date.timeIntervalSinceReferenceDate
            var lastShot = 0.0
            while Date().timeIntervalSince(start) < 60 {
                pump(0.01)
                let t = Date().timeIntervalSince(start)
                if t - lastShot >= 1.0 / 24, let image = capture(host, band) { frames.append((t, image)); lastShot = t }
                if done(samples, walks: 2) { break }
            }
            let f = faults(samples), w = walks(samples), turned = turns(samples)
            let label = "\(theme.name) clip"
            print("\(label): \(frames.count) frames over \(f1(CGFloat(frames.last?.time ?? 0))) s; \(samples.count) traced; walks \(w.map { String(format: "%.2f", $0) }); turns at \(turned.map { String(format: "%.2f s", $0.at - startRef) })")
            check(samples.count > 200 && f.moving > 100, "\(label): she walks in the app (\(samples.count) frames drawn, \(f.moving) moving)")
            check(w.count == 2 && w[1] > w[0] * 1.6, "\(label): two walks of different lengths (\(w.map { String(format: "%.2f", $0) }) of her travel)")
            check(f.moonwalks == 0, "\(label): she always faces the way she moves (\(f.moving) moving frames, \(f.moonwalks) otherwise)")
            let steps = turned.compactMap { $0.firstStep }
            check(turned.count == 2 && turned.allSatisfy { !$0.moved } && steps.count == 2 && steps.allSatisfy { $0 > 0 },
                  "\(label): before each walk back she turns on the spot and is drawn facing the new way before her first step (\(turned.count) turns; first step \(steps.map { String(format: "%.3f s", $0) }) after)")
            // 7834c6b: the turn takes no time; the frame after her rest draws her facing the new way, and
            // her walk starts at that same moment. Here too: no frame part-way round, and she steps off on
            // the next frame.
            check(turned.count == 2 && f.partway == 0 && steps.allSatisfy { $0 <= 0.05 } && turned.allSatisfy { $0.at - startRef > 0 },
                  "\(label): each turn is instant, as in 7834c6b: no frame drawn part-way round (\(f.partway) of \(samples.count)), and she steps off one frame later (\(steps.map { String(format: "%.3f s", $0) })); both turns in the clip, at \(turned.map { String(format: "%.2f s", $0.at - startRef) })")
            let out = samples.filter { $0.frame.minX + inset < margin - 0.5 || $0.frame.maxX - inset > $0.width - margin + 0.5 }
            check(out.isEmpty, "\(label): every traced frame inside the sidebar with its \(Int(margin)) pt margin")
            // The clip, a strip of frames from it, and the frames either side of each turn.
            let clipName = "ari-walk-clip-\(theme.name).mp4"
            let clip = shots.appendingPathComponent(clipName)
            try? files.removeItem(at: clip)
            if let first = frames.first?.image, let writer = try? AVAssetWriter(outputURL: clip, fileType: .mp4) {
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: first.width, AVVideoHeightKey: first.height])
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: first.width, kCVPixelBufferHeightKey as String: first.height])
                writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
                var written = 0
                for (time, image) in frames {
                    var buffer: CVPixelBuffer?
                    guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let pixelBuffer = buffer else { continue }
                    CVPixelBufferLockBaseAddress(pixelBuffer, [])
                    if let context = CGContext(data: CVPixelBufferGetBaseAddress(pixelBuffer), width: first.width, height: first.height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                        context.draw(image, in: CGRect(x: 0, y: 0, width: first.width, height: first.height))
                    }
                    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
                    while !input.isReadyForMoreMediaData { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
                    if adaptor.append(pixelBuffer, withPresentationTime: CMTime(seconds: time - frames[0].time, preferredTimescale: 600)) { written += 1 }
                }
                input.markAsFinished()
                var finished = false
                writer.finishWriting { finished = true }
                let deadline = Date().addingTimeInterval(20)
                while !finished && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                let bytes = (try? files.attributesOfItem(atPath: clip.path)[.size] as? Int) ?? 0
                check(finished && writer.status == .completed && written == frames.count && bytes > 10_000, "\(label) is written: \(written) frames, \(bytes) bytes, \(first.width)×\(first.height) px")
                taken.append(clipName)
            } else { check(false, "\(label) is written") }
            // A strip: about 16 frames across the clip, stacked, for reading without a player.
            if let strip = stack(stride(from: 0, to: frames.count, by: max(1, frames.count / 16)).map { frames[$0].image }) { save(strip, "ari-walk-strip-\(theme.name)"); taken.append("ari-walk-strip-\(theme.name)") }
            // Each turn up close: the clip's frames from 0.25 s before it to 0.25 s after.
            let clipTurns = turned.map { $0.at - startRef }   // clip times count from `start`, the same moment
            let near = frames.filter { frame in clipTurns.contains { abs(frame.time - $0) <= 0.25 } }.map { $0.image }
            if let strip = stack(near) { save(strip, "ari-turns-\(theme.name)"); taken.append("ari-turns-\(theme.name)") }
            // Pixels: she is drawn whole in every frame (no squeeze: her ink never falls far below its usual
            // amount, nor her width), on the line and inside the sidebar.
            var outsidePixels = 0, empty = 0, inks: [Int] = [], spans: [CGFloat] = []
            for (_, image) in frames {
                guard let pixels = Pixels(image, scale: scale) else { continue }
                let m = ari(pixels, lineRow: Int(40 * scale), from: 0, to: 348.5, backgroundX: 1)   // the split's own edge is at 349.5
                if m.count < 100 { empty += 1; print("clip frame without her: \(m.count) px") } else {
                    inks.append(m.count); spans.append(m.maxX - m.minX)
                    if m.minX < margin - 3 || m.maxX > 349.5 - margin + 3 { outsidePixels += 1; print("clip frame: \(f1(m.minX))–\(f1(m.maxX))") }
                }
            }
            check(empty == 0 && outsidePixels == 0, "\(label): in the pixels she is drawn in every frame and never nearer an edge than the margin (\(frames.count) frames)")
            let medianInk = inks.sorted()[inks.count / 2], medianSpan = spans.sorted()[spans.count / 2]
            let thinnest = spans.min() ?? 0, leastInk = inks.min() ?? 0
            check(Double(leastInk) >= 0.7 * Double(medianInk) && thinnest >= 0.85 * medianSpan,
                  "\(label): never squeezed: her narrowest frame is \(f1(thinnest)) pt of a usual \(f1(medianSpan)) pt, her least ink \(leastInk) px of a usual \(medianInk)")
        }
        do {
            // Resizing mid-walk: the sidebar is dragged narrower and wider while she walks.
            samples = []
            AriDividerStroll.plannedWalks = [-0.85, 0.85, -0.85]; AriDividerStroll.plannedRest = 0.8
            let (window, host) = openWindow(themes[1], sidebar: nil)
            defer { close(window) }
            let scale = window.backingScaleFactor
            guard let split = allViews(window.contentView!).compactMap({ $0 as? NSSplitView }).first(where: { $0.isVertical }) else { throw nativeFailure("split view not found") }
            split.setPosition(350, ofDividerAt: 0); pump(0.5)
            let widths: [CGFloat] = [350, 250, 320, 240, 300]
            var next = 0, lastMove = Date(), resizesMidWalk = 0
            var outsidePixels = 0, empty = 0, frames = 0
            let start = Date()
            while Date().timeIntervalSince(start) < 70 && !done(samples, walks: 3) {
                pump(0.02)
                let walking = samples.count > 2 && samples[samples.count - 1].position != samples[samples.count - 2].position
                if walking && Date().timeIntervalSince(lastMove) > 1.6 {
                    next = (next + 1) % widths.count
                    split.setPosition(widths[next], ofDividerAt: 0); lastMove = Date(); resizesMidWalk += 1
                    pump(0.05)
                }
                let width = split.arrangedSubviews[0].frame.width - 1   // short of the split's own edge
                if frames % 3 == 0, let image = capture(host, CGRect(x: 0, y: lineY - 40, width: width, height: 52)), let pixels = Pixels(image, scale: scale) {
                    let m = ari(pixels, lineRow: Int(40 * scale), from: 0, to: width, backgroundX: 1)
                    if m.count < 100 { empty += 1 } else if m.minX < margin - 3 || m.maxX > width - margin + 3 { outsidePixels += 1; print("outside: \(f1(m.minX))–\(f1(m.maxX)) in \(f1(width))") }
                    if resizesMidWalk == 2 && frames % 60 == 0 { save(image, "parchment-resize-mid-walk"); if !taken.contains("parchment-resize-mid-walk") { taken.append("parchment-resize-mid-walk") } }
                }
                frames += 1
            }
            let f = faults(samples), seen = Set(samples.map { Int($0.width.rounded()) })
            print("resize: \(samples.count) traced, widths \(seen.sorted()), \(resizesMidWalk) resizes mid-walk, walks \(walks(samples).map { String(format: "%.2f", $0) })")
            let out = samples.filter { $0.frame.minX + inset < margin - 0.5 || $0.frame.maxX - inset > $0.width - margin + 0.5 }
            check(resizesMidWalk >= 4 && seen.count >= 4, "the sidebar was resized \(resizesMidWalk) times while she walked (widths \(seen.sorted()))")
            check(out.isEmpty && empty == 0 && outsidePixels == 0, "she stays inside the sidebar with her margin while it's resized: every traced frame and every picture (\(out.count) and \(outsidePixels) outside, \(empty) without her)")
            check(f.moonwalks == 0 && f.partway == 0, "resizing never turns her motion against her facing (\(f.moving) moving frames)")

            // Reduce Motion on: she stops, centred, and stays put.
            store.setReduceMotion(true); pump(1.5)
            samples = []
            let width = split.arrangedSubviews[0].frame.width - 1
            print("Reduce Motion: sidebar \(f1(width + 1)) pt")
            let before = capture(host, CGRect(x: 0, y: lineY - 40, width: width, height: 52)); pump(3)
            let after = capture(host, CGRect(x: 0, y: lineY - 40, width: width, height: 52))
            let same = before.flatMap { b in after.map { a in (b.dataProvider?.data as Data?) == (a.dataProvider?.data as Data?) } } ?? false
            let centre = after.flatMap { Pixels($0, scale: scale) }.map { ari($0, lineRow: Int(40 * scale), from: 0, to: width, backgroundX: 1) }
            check(same && centre.map { abs(($0.minX + $0.maxX) / 2 - width / 2) <= 2 } == true && samples.allSatisfy { $0.still },
                  "Reduce Motion on: she stands still, centred (\(centre.map { f1(($0.minX + $0.maxX) / 2) } ?? "?") of \(f1(width))), the same picture 3 s later")
            if let after { save(after, "parchment-reduce-motion"); taken.append("parchment-reduce-motion") }
        }

        NSApplication.shared.appearance = nil
        try (taken.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("pictures.txt"), atomically: true, encoding: .utf8)
        print("Pictures in \(shots.path): \(taken.count)")
        print("SidebarFixTwoShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
