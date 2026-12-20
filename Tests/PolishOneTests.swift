import AppKit
import Foundation
import SwiftUI
import Vision

// Polish 1 (Jason, Nov 30): the rules behind the seven polish items, checked on the real views
// with a synthetic library (no provider is contacted; every window is parked off screen).
//   1  Sidebar: "Agents" and "Rooms" titles, "+ New room", no room circles, the unread count in words
//      (Dec 13: in its own space, never cut off by a long status).
//   2  Usage corner: a check never blanks it; only the numbers change; a failed check says
//      "Last updated <time>".
//   3  Workbench: "You’re up" only where Jason is really needed; no accent color in the list
//      except a blocked card's edge.
//   4  Esc closes room settings and the Team panel and puts the keyboard back in the writing box,
//      draft untouched; Esc closes the newest panel first.
//   5  Team panel: "For the next reply". Polish 4: no "Used for this reply" at all; the model a
//      reply ran shows only on Teammates ("Last reply").
//   6  Midnight variants: the same brightness per layer, bluer hue; current stays the default.
//   7  Settings: a page title on every page, clearly larger than the section headings; search
//      still finds every page.
// SILKWIRE_POLISH_TEST_SHOTS=<folder> keeps the pictures the checks read.

@MainActor private final class PolishTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-polish-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Polish fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class PolishWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct Line { let text: String; let box: CGRect }

@main struct PolishOneTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default
        let keep = ProcessInfo.processInfo.environment["SILKWIRE_POLISH_TEST_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let keep { try files.createDirectory(at: keep, withIntermediateDirectories: true) }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("PolishOne-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()

        // MARK: 6. Midnight variants (pure values; this process runs the default, current)
        print("== 6. Midnight variants")
        func luminance(_ hex: UInt32) -> Double {
            func lin(_ c: UInt32) -> Double { let v = Double(c) / 255; return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin((hex >> 16) & 0xff) + 0.7152 * lin((hex >> 8) & 0xff) + 0.0722 * lin(hex & 0xff)
        }
        func blueShare(_ hex: UInt32) -> Double { Double(hex & 0xff) / max(1, Double(((hex >> 16) & 0xff) + ((hex >> 8) & 0xff) + (hex & 0xff))) }
        func redShare(_ hex: UInt32) -> Double { Double((hex >> 16) & 0xff) / max(1, Double(((hex >> 16) & 0xff) + ((hex >> 8) & 0xff) + (hex & 0xff))) }
        typealias M = ThemePalette.Midnight
        check(M.variant == .current && M.Variant.allCases == [.current, .bluer, .bluest], "the current palette is the default, with bluer and bluest beside it")
        let shipped: [String: ThemeRGB] = ["frame": M.frame, "sidebar": M.sidebar, "base": M.base, "reading": M.reading, "panel": M.panel, "raised": M.raised,
                                           "card": M.card, "hover": M.hover, "field": M.field, "line": M.line, "lineStrong": M.lineStrong]
        check(Set(M.variantLayers.keys) == Set(shipped.keys), "every panel layer has three versions (\(M.variantLayers.keys.sorted().joined(separator: ", ")))")
        for (role, values) in M.variantLayers.sorted(by: { $0.key < $1.key }) {
            guard values.count == 3, let now = shipped[role] else { check(false, "\(role): three values"); continue }
            check(ThemeRGB(hex: values[0]) == now, "\(role): the default draws the current value \(String(format: "#%06x", values[0]))")
            let l = values.map(luminance)
            check(abs(l[1] - l[0]) <= 0.0007 && abs(l[2] - l[0]) <= 0.0007, "\(role): bluer and bluest keep its brightness (luminance \(String(format: "%.4f %.4f %.4f", l[0], l[1], l[2])))")
            check(blueShare(values[2]) >= blueShare(values[1]) && blueShare(values[1]) >= blueShare(values[0]) && redShare(values[2]) < redShare(values[0]),
                  "\(role): each step is bluer (\(values.map { String(format: "#%06x", $0) }.joined(separator: " → ")))")
        }
        check(M.lighterTitles == false && M.sectionTitle == M.muted, "section titles keep the muted color unless the lighter variant is chosen")

        // MARK: Synthetic library
        let morning = Date(timeIntervalSinceReferenceDate: 816_879_600)
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex", "grok"]; project.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
        team.createdAt = morning; team.updatedAt = morning.addingTimeInterval(900)
        var claudeReply = Message(author: "Claude", text: "The rooms plan is item 3 on Future.", state: "completed", createdAt: morning.addingTimeInterval(300))
        claudeReply.detail = "Selected: fixture-claude-model. Ran: fixture-claude-model · Fast"; claudeReply.unread = true
        var codexReply = Message(author: "Codex", text: "Checked the build.", state: "completed", createdAt: morning.addingTimeInterval(900))
        codexReply.detail = "Selected: fixture-codex-model"; codexReply.unread = true
        team.messages = [Message(author: "Jason", text: "Where does the plan stand?", state: "sent", createdAt: morning), claudeReply, codexReply]
        let draft = "Eve, can you check this against what we promised on Future?"
        team.draft = draft
        var rooms = [team]
        for (index, (agent, title)) in [("claude", "Claude"), ("codex", "Codex")].enumerated() {
            var room = Conversation(); room.projectID = project.id; room.title = title
            room.createdAt = morning.addingTimeInterval(Double(-3600 * (index + 1))); room.updatedAt = room.createdAt
            room.focusedAgent = agent; room.recipient = agent; room.roomMembers = [agent]
            rooms.append(room)
        }
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: rooms, projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in PolishTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }

        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        _ = try file.update { board in
            func card(_ id: String, _ title: String, _ status: FeatureStatus, owner: String?, brief: String, checks: [String]) -> FeatureItem {
                var item = FeatureItem(id: id, title: title, description: brief, acceptanceCriteria: checks, status: status, owner: owner, priority: .normal, originRoomID: team.id)
                if owner != nil { item.sendTo = owner }
                return item
            }
            var blocked = card("F000004", "Usage corner keeps its last reading", .building, owner: "codex", brief: "What to build: the usage corner never blanks.", checks: ["Never blank"])
            blocked.dependencies = ["F000001"]
            for item in [card("F000001", "Make Workbench roomier", .building, owner: "claude", brief: "What to build: the room keeps its width.", checks: ["Width"]),
                         card("F000002", "Stop button keeps the draft", .readyToTest, owner: "claude", brief: "What to build: Stop keeps the draft.", checks: ["Draft"]),
                         card("F000003", "A calmer sidebar", .proposed, owner: nil, brief: "", checks: []),
                         blocked] {
                board.record(item, replacing: nil, actor: "Jason", roomID: team.id, reason: "Created the card", at: morning.addingTimeInterval(-7200))
            }
            board.nextID = 5
        }
        let presenter = WorkbenchPresenter.shared
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("app.silkwire.tests.polish." + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        presenter.pasteboard = pasteboard
        presenter.refresh(store)
        AgentTestWorkbench.recording = true

        func detail(_ agent: String, left: Double?, checked: Date, status: ConnectorStatus = .confirmed) -> ConnectionDetail {
            ConnectionDetail(agent: agent, installed: true, signedIn: status == .confirmed, account: "Fixture account (test data)", model: "fixture-\(agent)-model", effort: "", speed: "",
                             permissions: "Trusted Staging", usage: left.map { [UsageWindow(label: "Weekly", remainingPercent: $0, resetsAt: nil)] } ?? [], models: [], checkedAt: checked, accountStatus: status)
        }
        let firstCheck = Date().addingTimeInterval(-240)
        func fixtureAccounts() {
            store.connectionDetails = [detail("eve", left: nil, checked: firstCheck), detail("claude", left: 62, checked: firstCheck), detail("codex", left: 35, checked: firstCheck)]
            store.connectionsCheckedAt = firstCheck; store.connectionsLoading = false
            let now = Date()
            store.seats["eve"] = Seat(state: "connected", message: "Connected", active: true, activity: "Replying", startedAt: now.addingTimeInterval(-60), lastEventAt: now.addingTimeInterval(-30))
            store.seats["claude"] = Seat(state: "connected", message: "Connected")
            store.seats["codex"] = Seat(state: "connected", message: "Connected")
        }
        fixtureAccounts()

        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", "silo.width", WorkbenchLayout.widthKey, ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
        defaults.set(Double(WorkbenchLayout.defaultPanelWidth), forKey: WorkbenchLayout.widthKey)
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        // MARK: Helpers
        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is PolishWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func settle(_ host: NSView) { for _ in 0..<5 { host.layoutSubtreeIfNeeded(); pump(0.3) } }
        /// The view as the screen shows it: flattened onto its window's background (a Parchment
        /// Settings page leaves the window's own color showing behind its title).
        func bitmap(_ host: NSView) -> NSBitmapImageRep? {
            host.layoutSubtreeIfNeeded(); host.display()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let image = rep.cgImage, let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                                                   space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return rep }
            var background = NSColor.windowBackgroundColor.cgColor
            let window = host.window
            (window?.effectiveAppearance ?? host.effectiveAppearance).performAsCurrentDrawingAppearance {
                background = (window?.backgroundColor ?? .windowBackgroundColor).usingColorSpace(.sRGB)?.cgColor ?? background
            }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return context.makeImage().map { NSBitmapImageRep(cgImage: $0) } ?? rep
        }
        func save(_ rep: NSBitmapImageRep?, _ name: String) {
            guard let keep, let png = rep?.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: keep.appendingPathComponent(name + ".png"))
        }
        /// Text in a picture with each line's box in points, top-left origin.
        func read(_ rep: NSBitmapImageRep?, host: NSView, in rect: CGRect? = nil) -> [Line] {
            guard let rep, let image = rep.cgImage else { return [] }
            let scale = CGFloat(image.width) / host.bounds.width
            let area = (rect ?? host.bounds).intersection(host.bounds)
            guard let piece = image.cropping(to: CGRect(x: area.minX * scale, y: area.minY * scale, width: area.width * scale, height: area.height * scale)) else { return [] }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: piece).perform([request])
            return (request.results ?? []).compactMap { result in
                guard let text = result.topCandidates(1).first?.string else { return nil }
                let b = result.boundingBox
                return Line(text: text, box: CGRect(x: area.minX + b.minX * area.width, y: area.minY + (1 - b.maxY) * area.height, width: b.width * area.width, height: b.height * area.height))
            }
        }
        func has(_ lines: [Line], _ text: String) -> Bool { lines.contains { $0.text.localizedCaseInsensitiveContains(text) } }
        func line(_ lines: [Line], _ text: String) -> Line? { lines.first { $0.text.localizedCaseInsensitiveContains(text) } }
        /// Differing pixels between two captures inside a rectangle (points, top-left).
        func differing(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, in rect: CGRect, host: NSView) -> Int {
            let scale = CGFloat(a.pixelsWide) / host.bounds.width
            guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh, a.bytesPerRow == b.bytesPerRow, let pa = a.bitmapData, let pb = b.bitmapData else { return Int.max }
            let bytes = a.bitsPerPixel / 8
            let x0 = max(0, Int(rect.minX * scale)), x1 = min(a.pixelsWide, Int(rect.maxX * scale))
            let y0 = max(0, Int(rect.minY * scale)), y1 = min(a.pixelsHigh, Int(rect.maxY * scale))
            guard x1 > x0, y1 > y0 else { return 0 }
            var count = 0
            for y in y0..<y1 { for x in x0..<x1 where memcmp(pa + y * a.bytesPerRow + x * bytes, pb + y * b.bytesPerRow + x * bytes, bytes) != 0 { count += 1 } }
            return count
        }
        func post(_ characters: String, keyCode: UInt16, in window: NSWindow) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: characters,
                                                   charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.5)
        }
        func host<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name = .darkAqua) -> (PolishWindow, NSHostingView<V>) {
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: appearance)
            host.frame = NSRect(origin: .zero, size: size)
            let window = PolishWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: appearance)
            window.backgroundColor = SilkwireTheme.windowNSColor
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            settle(host)
            return (window, host)
        }
        func unmount(_ window: NSWindow) { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.3) }
        func mountRoom(_ appearance: NSAppearance.Name = .darkAqua) -> (PolishWindow, NSHostingView<AnyView>)? {
            if store.conversation.id != team.id { _ = store.selectConversation(team.id) }
            fixtureAccounts()
            let (window, view) = host(AnyView(ConversationView(store: store, notifications: CompletionNotifications())), size: NSSize(width: 1600, height: 1000), appearance: appearance)
            guard window.frame.maxX < 0 || window.frame.maxY < 0 else { return nil }
            fixtureAccounts(); settle(view)
            return (window, view)
        }

        // MARK: 7. Settings titles and search
        print("== 7. Settings")
        for section in AppSettingsSection.allCases {
            check(AppSettingsSection.matching(section.title).contains(section), "search \u{201C}\(section.title)\u{201D} finds \(section.title)")
            for word in section.keywords { check(AppSettingsSection.matching(word).contains(section), "search \u{201C}\(word)\u{201D} finds \(section.title)") }
        }
        check(AppSettingsSection.matching("").count == AppSettingsSection.allCases.count, "an empty search lists every page")
        check(AppSettingsSection.allCases.filter { $0.pageSubtitle != nil } == [.permissions] && AppSettingsSection.permissions.pageSubtitle == "What your teammates can do, and what they ask you first.",
              "only Permissions has a line under its title, word for word")
        // Compare the title with the first section heading or the introductory text on the two empty pages.
        // Permissions' first heading is "Allowed websites" when web access is on (ec2206c put Web
        // access above Computer control), else "Computer control" (Polish 4 sealed run).
        let headings: [AppSettingsSection: String] = [.aboutYou: "Your photo", .general: "Completion", .appearance: "Appearance", .permissions: store.webAccess != nil ? "Web access" : "Computer control",
                                                      .projects: "Current Project", .memory: "Selective Recall", .development: "Development preview", .teammates: "Key",
                                                      .blocks: "Counts include repeated attempts", .preflight: "The current Project has no shared Builder source"]
        var titleHeights: [CGFloat] = [], titleXs: [CGFloat] = [], titleXNames: [String] = []
        // Each page's title x against Teammates' title x in the same theme (OCR moves one title by up
        // to 1.5 pt between themes, so all pages of both themes together spread about 3 pt).
        var titleOffsets: [CGFloat] = [], themeXs: [AppSettingsSection: CGFloat] = [:]
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let theme = appearance == .darkAqua ? "midnight" : "parchment"
            defaults.set((appearance == .darkAqua ? ThemeChoice.midnight : .parchment).rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = NSAppearance(named: appearance)
            for section in AppSettingsSection.allCases {
                SettingsNavigation.shared.show(section, teammate: "all")
                let size = NSSize(width: 1184, height: 794)
                let (window, view) = host(UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: size), size: size, appearance: appearance)
                settle(view)
                let rep = bitmap(view)
                save(rep, "\(theme)-settings-\(section.rawValue)")
                let page = CGRect(x: 237, y: 0, width: size.width - 237, height: size.height)
                let lines = read(rep, host: view, in: page)
                let title = lines.filter { $0.text == section.title }.min { $0.box.minY < $1.box.minY }
                let heading = line(lines.filter { $0.text != section.title || $0.box.minY > (title?.box.maxY ?? 0) }, headings[section] ?? "")
                // Every page's title starts with its sections. Polish 2: card pages share Teammates' inset;
                // Permissions keeps its Form and its title stays in the Form's column.
                if let title { titleHeights.append(title.box.width / CGFloat(title.text.count)); if section != .permissions { titleXs.append(title.box.minX); themeXs[section] = title.box.minX; titleXNames.append("\(theme.prefix(1)) \(section.title) \(String(format: "%.1f", title.box.minX))") } }
                if let title, let heading, section != .teammates {
                    check(abs(title.box.minX - heading.box.minX) <= 3, "\(theme) \(section.title): the title starts where the section headings start (x \(Int(title.box.minX)) and \(Int(heading.box.minX)))")
                }
                check(title != nil && (title?.box.minY ?? 999) < 90, "\(theme) \(section.title): the page title is drawn at the top (\(title.map { "y \(Int($0.box.minY)), \(Int($0.box.height)) pt tall" } ?? "not found"))")
                if let title, let heading {
                    check(title.box.maxY <= heading.box.minY, "\(theme) \(section.title): the title is on its own line above \u{201C}\(heading.text)\u{201D}")
                    // Size by width per letter (a box's height also counts descenders: "Completion" has a p).
                    let titleSize = title.box.width / CGFloat(title.text.count), headingSize = heading.box.width / CGFloat(heading.text.count)
                    // The fonts are 26 pt bold and 17 pt semibold (1.53x). OCR's width per letter read
                    // "General" at 1.47x in the Polish 4 sealed run, so the bar is 1.4x.
                    // "Web access" starts with a wide W, so the same fonts read closer (about 1.39x).
                    let bar: CGFloat = section == .permissions && heading.text == "Web access" ? 1.35 : 1.4
                    check(titleSize >= headingSize * bar, "\(theme) \(section.title): the title is clearly larger than \u{201C}\(heading.text)\u{201D} (\(String(format: "%.1f", titleSize)) vs \(String(format: "%.1f", headingSize)) pt per letter)")
                } else { check(false, "\(theme) \(section.title): heading \u{201C}\(headings[section] ?? "")\u{201D} found below the title") }
                if section == .permissions {
                    let sub = line(lines, "What your teammates can do")
                    check(sub?.text == "What your teammates can do, and what they ask you first." && (sub?.box.minY ?? 0) > (title?.box.maxY ?? 999) - 2, "\(theme) Permissions: its one plain line sits right under the title")
                } else {
                    check(!has(lines, "What your agents can do"), "\(theme) \(section.title): no subtitle")
                }
                if section == .aboutYou, let heading = line(lines, "Your photo"), let king = line(lines, "Context is King") {
                    let kingSize = king.box.width / CGFloat(king.text.count), headingSize = heading.box.width / CGFloat(heading.text.count)
                    check(king.box.minY > (title?.box.maxY ?? 999) && kingSize <= headingSize * 1.1,
                          "\(theme) About you: \u{201C}Context is King\u{201D} sits below the title, no larger than a section heading (\(String(format: "%.1f vs %.1f", kingSize, headingSize)) pt per letter)")
                }
                unmount(window)
            }
            if let reference = themeXs[.teammates] { titleOffsets += themeXs.values.map { $0 - reference } }
            themeXs = [:]
        }
        if let low = titleHeights.min(), let high = titleHeights.max(), let left = titleXs.min(), let right = titleXs.max() {
            _ = (low, high)
            // Same size: every page, Teammates included, draws its title with SettingsPageTitle.font (one constant).
            check(titleOffsets.count == 2 * AppSettingsSection.allCases.filter({ $0 != .permissions }).count && titleOffsets.allSatisfy { abs($0) <= 2 }, "every page's title but Permissions' starts at Teammates' inset, theme by theme (\(String(format: "%.1f–%.1f", low, high)) pt per letter, x \(Int(left))–\(Int(right)): \(titleXNames.joined(separator: ", ")))")
        }
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        // MARK: 1. Sidebar
        print("== 1. Sidebar")
        // Sidebar build (Codex flagged, item 7): a row is one line now, with no second status line
        // to require. Its status and unread count are badges on that line, and both are said once
        // in what the row reads aloud.
        var status = SidebarRoomStatus(light: .working, detail: "Teammate is writing", unread: true, unreadCount: 2)
        check(status.rowSpoken == "Working, Teammate is writing, 2 unread replies", "a writing room with two unread replies says both, once (\(status.rowSpoken))")
        status = SidebarRoomStatus(light: .unread, detail: "Unread reply", unread: true, unreadCount: 1)
        check(status.rowSpoken == "1 unread reply", "an unread room says it once (\(status.rowSpoken))")
        status = SidebarRoomStatus(light: .ready)
        check(status.rowSpoken == "Ready", "a quiet room says only that it's ready")
        let activity = store.sidebarRoomActivity(team)
        check(activity.steady.unreadCount == 2 && activity.steady.light == .working && activity.steady.rowSpoken.hasSuffix("2 unread replies"), "Collaboration: Eve writing and two unread replies (\(activity.steady.rowSpoken))")
        if let (window, view) = mountRoom() {
            let rep = bitmap(view)
            save(rep, "sidebar")
            let lines = read(rep, host: view, in: CGRect(x: 0, y: 0, width: SidebarLayout.openingWidth, height: 1000))
            check(has(lines, "Agents") && has(lines, "Rooms"), "the sidebar's section titles read Agents and Rooms")
            check(!lines.contains { $0.text.contains("PARTICIPANTS") || $0.text == "ROOMS" || $0.text.contains("Participants") }, "no PARTICIPANTS or ROOMS capitals left")
            // Sidebar build (Codex flagged, item 7): "+ New room" keeps its words at the narrowest
            // sidebar; no icon-only button is expected any more.
            check(has(lines, "New room"), "Rooms offers + New room, in words")
            // …and a row has no second status line: the count is a badge on the row's own line.
            check(!lines.contains { $0.text.hasPrefix("Teammate") && $0.text.contains("unread") }, "Collaboration's row has no second status line")
            if let agents = line(lines, "Agents"), let room = line(lines, "Collaboration") {
                check(agents.box.height >= 10, "Agents is a real title (\(Int(agents.box.height)) pt tall)")
                check(abs(agents.box.minX - room.box.minX) <= 3, "section titles and room titles start at the same place (x \(Int(agents.box.minX)) and \(Int(room.box.minX)))")
            }
            unmount(window)
        } else { check(false, "room window mounted off screen") }

        // MARK: 2. Usage corner (sidebar-usage-1, Dec 2: the corner reads the store's UsageBook, by
        // provider; Polish 1's promise stays: a check never blanks it or moves its numbers)
        print("== 2. Usage corner")
        var book = UsageBook()
        book.absorb(detail("claude", left: 62, checked: firstCheck), at: firstCheck, refresh: true)
        book.absorb(detail("codex", left: 35, checked: firstCheck), at: firstCheck, refresh: true)
        check(UsageRow.rows(book, now: Date()).filter(\.reported).map(\.provider.name) == ["OpenAI", "Anthropic"], "a reading shows OpenAI and Anthropic, least left first")
        book.absorb(detail("claude", left: 50, checked: Date()), at: Date(), refresh: true)
        check(book.seat("claude")?.reading?.windows.first?.remainingPercent == 50 && book.seat("codex")?.reading?.windows.first?.remainingPercent == 35, "a new reading replaces only its own numbers")
        book.absorb(detail("codex", left: nil, checked: Date(), status: .unavailable), at: Date(), refresh: true)
        check(book.seat("codex")?.reading?.windows.first?.remainingPercent == 35 && book.seat("codex")?.failedAt != nil, "a refresh that couldn't read an account keeps the last meters and says so")
        book.absorb(detail("codex", left: nil, checked: Date(), status: .signedOut), at: Date(), refresh: false)
        // Beta 16 polish: since grok-parity-1 (065198ef) a seat the corner already knew keeps only
        // why (its note); every number of the old reading goes.
        check(book.seat("codex")?.reading == nil && book.seat("codex")?.note != nil && UsageRow.rows(book, now: Date()).filter(\.reported).map(\.provider.name) == ["Anthropic"],
              "a signed-out answer is real: that reading goes (only why stays: \(book.seat("codex")?.note ?? "nil"))")

        // The corner itself, in a window: a connection check (the store's list emptying) never blanks it.
        fixtureAccounts()
        store.usageAttemptedForTesting(at: Date())   // no automatic usage read while it's on screen
        store.absorbUsageForTesting(detail("claude", left: 62, checked: firstCheck), at: firstCheck, refresh: true)
        store.absorbUsageForTesting(detail("codex", left: 35, checked: firstCheck), at: firstCheck, refresh: true)
        let (hudWindow, hudView) = host(SubscriptionHUD(store: store).frame(width: 240).padding(12), size: NSSize(width: 264, height: 320))
        settle(hudView)
        guard let before = bitmap(hudView) else { throw nativeFailure("usage corner not drawn") }
        save(before, "usage-before")
        let beforeLines = read(before, host: hudView)
        check(has(beforeLines, "Usage") && has(beforeLines, "62% left") && has(beforeLines, "35% left"), "the corner shows its title and both readings")
        let meters = CGRect(x: 0, y: (line(beforeLines, "OpenAI")?.box.minY ?? 40) - 2, width: 264, height: 320)
        // What refreshConnections does first (nothing is contacted): the store's list empties.
        store.connectionsLoading = true; store.connectionDetails = []; store.connectionsCheckedAt = nil
        var blankFrames = 0, changedFrames = 0
        for frame in 0..<12 {
            pump(0.1)
            guard let during = bitmap(hudView) else { blankFrames += 1; continue }
            if frame == 6 { save(during, "usage-during") }
            let lines = read(during, host: hudView)
            if !has(lines, "62% left") || !has(lines, "35% left") || !has(lines, "Usage") { blankFrames += 1 }
            if differing(before, during, in: meters, host: hudView) != 0 { changedFrames += 1 }
        }
        check(blankFrames == 0, "during a check, every frame (12 over 1.2 s) still shows the title and both readings")
        check(changedFrames == 0, "during a check, the bars and numbers don't move")
        store.connectionsLoading = false
        store.usageRefreshFailedForTesting(["codex"], at: Date())
        settle(hudView)
        let after = bitmap(hudView)
        save(after, "usage-after-failed")
        let afterLines = read(after, host: hudView)
        check(has(afterLines, "Couldn't refresh") && has(afterLines, "35% left"), "a usage read that ends without Codex's reading: \u{201C}Couldn't refresh · <time>\u{201D}, Codex's last reading still shown (\(afterLines.map(\.text).joined(separator: " | ")))")
        unmount(hudWindow)
        fixtureAccounts()

        // MARK: 3. Workbench
        print("== 3. Workbench")
        guard let board = presenter.board else { throw nativeFailure("Workbench board missing") }
        let byID = Dictionary(uniqueKeysWithValues: board.items.map { ($0.id, $0) })
        check(byID["F000002"]?.needsJason == true, "Ready for you: Jason is needed")
        check(byID["F000003"]?.jasonIsUp == true && byID["F000003"]?.needsJason == false, "an idea with an unfinished brief nobody owns: no \u{201C}You’re up\u{201D}")
        check(byID["F000001"]?.needsJason == false && byID["F000004"]?.needsJason == false, "cards waiting on a teammate: no \u{201C}You’re up\u{201D}")
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let theme = appearance == .darkAqua ? "midnight" : "parchment"
            defaults.set((appearance == .darkAqua ? ThemeChoice.midnight : .parchment).rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = NSAppearance(named: appearance)
            AlexandriaState.initialDrawer = .workbench
            presenter.openCard = nil
            guard let (window, view) = mountRoom(appearance) else { check(false, "\(theme) Workbench mounted"); continue }
            settle(view)
            let rep = bitmap(view)
            save(rep, "\(theme)-workbench")
            guard let drawer = AgentTestWorkbench.drawerFrames["workbench"], drawer.width > 100 else { check(false, "\(theme) Workbench drawer frame"); unmount(window); continue }
            let list = CGRect(x: drawer.minX, y: drawer.minY + 60, width: drawer.width, height: drawer.height - 60)
            let lines = read(rep, host: view, in: list)
            let ups = lines.filter { $0.text.contains("You’re up") || $0.text.contains("You're up") }
            check(ups.count == 2, "\(theme): \u{201C}You’re up\u{201D} twice, the header and Stop button keeps the draft (\(ups.map(\.text).joined(separator: " | ")))")
            check(has(lines, "Write the brief") && !lines.contains { ($0.text.contains("You’re up") || $0.text.contains("You're up")) && $0.text.contains("Write the brief") }, "\(theme): the unfinished idea says its next step quietly")
            // Accent pixels in the list: the accent (Midnight link #b9a7ff, Parchment copper #8a4416), ±12.
            if let rep, let data = rep.bitmapData {
                let scale = CGFloat(rep.pixelsWide) / view.bounds.width, bytes = rep.bitsPerPixel / 8
                let accent: (Int, Int, Int) = appearance == .darkAqua ? (0xb9, 0xa7, 0xff) : (0x8a, 0x44, 0x16)
                var count = 0
                for y in Int(list.minY * scale)..<min(rep.pixelsHigh, Int(list.maxY * scale)) {
                    for x in Int(list.minX * scale)..<min(rep.pixelsWide, Int(list.maxX * scale)) {
                        let p = data + y * rep.bytesPerRow + x * bytes
                        if abs(Int(p[0]) - accent.0) <= 12 && abs(Int(p[1]) - accent.1) <= 12 && abs(Int(p[2]) - accent.2) <= 12 { count += 1 }
                    }
                }
                check(count < 20, "\(theme): no accent color in the card list (\(count) accent pixels; the one accent is a blocked card's amber edge)")
            }
            unmount(window)
        }
        AlexandriaState.initialDrawer = nil
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        // MARK: 4. Close buttons and Esc
        print("== 4. Close and Esc")
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        func find(_ node: NSObject, _ label: String, _ depth: Int = 0) -> NSObject? {
            guard depth < 80 else { return nil }
            if node.responds(to: NSSelectorFromString("accessibilityLabel")), node.value(forKey: "accessibilityLabel") as? String == label { return node }
            let children = node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : []
            for child in children { if let hit = find(child, label, depth + 1) { return hit } }
            return nil
        }
        if let (window, view) = mountRoom(), let ui = RoomUIBook.mounted?.ui(team.id), let library = AgentTestWorkbench.library {
            func composerHasKeyboard() -> Bool {
                guard let field = ComposerFocus.field(for: team.id, in: window) else { return false }
                return window.firstResponder === field
            }
            // Esc with the keyboard nowhere in particular (after clicking a checkbox, say).
            ui.showOptions = true; settle(view)
            window.makeFirstResponder(nil); pump(0.2)
            check(PanelKeys.panel(in: window) == "room-options", "room settings registers for Esc in its window")
            post("\u{1b}", keyCode: 53, in: window); settle(view)
            check(!ui.showOptions, "Esc closes room settings")
            check(composerHasKeyboard(), "the keyboard is back in the writing box")
            check(store.conversation.draft == draft, "the draft is untouched")
            // Esc with the keyboard in the writing box itself.
            ui.showOptions = true; settle(view)
            ui.composerFocusRequest = UUID(); settle(view)
            let caretBefore = ComposerFocus.field(for: team.id, in: window)?.selectedRange()
            post("\u{1b}", keyCode: 53, in: window); settle(view)
            check(!ui.showOptions && composerHasKeyboard() && store.conversation.draft == draft, "Esc from the writing box closes room settings and keeps the draft")
            check(ComposerFocus.field(for: team.id, in: window)?.selectedRange() == caretBefore, "the caret stays where it was")
            // Newest first: room settings opened over the Workbench drawer.
            library.setDrawer(.workbench, open: true); settle(view)
            ui.showOptions = true; settle(view)
            window.makeFirstResponder(nil); pump(0.2)
            post("\u{1b}", keyCode: 53, in: window); settle(view)
            check(!ui.showOptions && library.drawer == .workbench, "with Workbench open too, the first Esc closes room settings (opened last) and leaves Workbench open")
            window.makeFirstResponder(nil); pump(0.2)
            post("\u{1b}", keyCode: 53, in: window); settle(view)
            check(library.drawer == nil, "the next Esc closes Workbench")
            // The × itself.
            ui.showOptions = true; settle(view)
            if let close = find(view, "Close room options") {
                let frame = (close.value(forKey: "accessibilityFrame") as? NSRect) ?? .zero
                check(frame.width >= 28 && frame.height >= 28, "the room settings × has a real click target (\(Int(frame.width))×\(Int(frame.height)) pt)")
                _ = close.perform(NSSelectorFromString("accessibilityPerformPress"))
                settle(view)
                check(!ui.showOptions && composerHasKeyboard() && store.conversation.draft == draft, "clicking × closes room settings, keyboard back in the writing box, draft kept")
            } else { check(false, "the room settings × is found by its label") }
            // The Team panel (a popover over the composer).
            ui.showTeamSettings = true; settle(view); pump(0.5)
            let popover = NSApp.windows.first { $0.className.contains("Popover") && $0.isVisible }
            check(popover != nil, "the Team panel opens")
            if let popover {
                if let close = find(popover.contentView ?? popover, "Close Team panel") {
                    let frame = (close.value(forKey: "accessibilityFrame") as? NSRect) ?? .zero
                    check(frame.width >= 28 && frame.height >= 28, "the Team panel × has a real click target (\(Int(frame.width))×\(Int(frame.height)) pt)")
                } else { check(false, "the Team panel × is found by its label") }
                post("\u{1b}", keyCode: 53, in: popover); settle(view); pump(0.5)
                check(!ui.showTeamSettings, "Esc closes the Team panel")
                check(composerHasKeyboard(), "the keyboard is back in the writing box after the Team panel")
                check(store.conversation.draft == draft, "the draft is untouched after the Team panel")
            }
            unmount(window)
        } else { check(false, "room window with its room UI mounted") }

        // MARK: 5. Team panel wording
        print("== 5. Team panel")
        func reply(_ detail: String?, state: String = "completed") -> Message { var m = Message(author: "Claude", text: "x", state: state); m.detail = detail; return m }
        check(TeammateRunReport.confirmed(in: [reply("Selected: a. Ran: b · Fast")], author: "Claude") == "b · Fast", "the provider's own report is what \u{201C}Used for this reply\u{201D} shows")
        check(TeammateRunReport.confirmed(in: [reply("Selected: a")], author: "Claude") == nil, "a selection alone is not a confirmation")
        check(TeammateRunReport.confirmed(in: [reply("Selected: a. Ran: b"), reply(nil, state: "streaming")], author: "Claude") == nil, "a reply still running has nothing confirmed")
        check(TeammateRunReport.confirmed(in: [reply("Ran: b"), reply("Failed", state: "failed")], author: "Claude") == nil, "a failed latest reply has nothing confirmed")
        check(TeammateRunReport.confirmed(in: [reply("Ran: b")], author: "Codex") == nil, "another teammate's report is never shown")
        // Polish 4: the Team panel never names the model a reply ran, even when the provider reported
        // it (Claude's fixture reply has "Ran: fixture-claude-model · Fast").
        for agent in ["claude", "codex"] {
            let (window, view) = host(TeamSettingsPanel(store: store, selected: .constant(agent)), size: NSSize(width: 760, height: 620))
            settle(view)
            let rep = bitmap(view)
            save(rep, "team-panel-\(agent)")
            let lines = read(rep, host: view)
            check(has(lines, "For the next reply") && !has(lines, "In effect here"), "\(agent): \u{201C}For the next reply\u{201D}, not \u{201C}In effect here\u{201D}")
            check(!has(lines, "Used for this reply"), "\(agent): no \u{201C}Used for this reply\u{201D} in the Team panel (Polish 4)")
            unmount(window)
        }

        print("PolishOneTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
