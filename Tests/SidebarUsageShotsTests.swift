import AppKit
import Foundation
import SwiftUI
import Vision

// Sidebar + Usage 1 (Jason, Dec 2): pictures from the app's own views, in Midnight and Parchment,
// with a synthetic library (a made-up "Booking app" Project; never Jason's data) and made-up usage
// readings. No provider is contacted: the teammates are scripted and the usage book is seeded, with
// the automatic read held off. Every window is parked off screen by AgentTestOffscreen and drawn
// from its own views; nothing on the real screen is captured. The clock is fixed (2:50 PM, Tue Dec 1).
//
// Pictures, per theme:
//   room                 the room window, 1500 × 900
//   sidebar              cut from it: Ari alone on the divider (fix 1), no wordmark, web line or Find field; Usage by provider. Anthropic
//                        (Claude, 18% left, "Couldn't refresh · 2:42 PM"), OpenAI (Codex 94%; Eve is
//                        on OpenAI too and reported nothing), SpaceXSI Not reported
//   usage                the Usage corner from that picture, larger
//   sidebar-all          every provider reporting (SpaceXSI 40%): sorted 18%, 40%, 94%
//   usage-all            its Usage corner
//   settings-teammates   Settings › Teammates: "Check usage every 1 hr (default)"
// Where they go: SILKWIRE_SIDEBAR_USAGE_SHOTS=<folder>; else, in a sealed run (SILKWIRE_SOURCE_CHECKOUT
// set), <checkout>/output/sidebar-usage-1-shots; else a temporary folder that is removed afterwards.

@MainActor private final class SidebarUsageShotsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-sidebar-usage-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class SidebarUsageShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct SidebarUsageShotsTests {
    struct Line { let text: String; let box: CGRect }   // box in points, from the top left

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
        let keep: String? = environment["SILKWIRE_SIDEBAR_USAGE_SHOTS"] ?? environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/sidebar-usage-1-shots" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("sidebar-usage-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("SidebarUsageShots-" + UUID().uuidString)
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
        let readAt = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 13, minute: 42))!
        let failedAt = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 14, minute: 42))!
        let friday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 9))!.timeIntervalSince1970
        var project = Project(); project.name = "Booking app"; project.participants = ["eve", "claude", "codex", "grok"]; project.autoPlaceholder = false; project.expanded = true
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"; team.roomMembers = ["eve", "claude", "codex", "grok"]
        var ask = Message(author: ReplyScroll.userAuthor, text: "Can the booking form hold a member's slot while they confirm?", state: "sent", createdAt: fixed.addingTimeInterval(-9 * 60))
        ask.unread = nil
        let reply = Message(author: "Claude", text: "Yes. The form keeps the slot for ten minutes while the member confirms.", state: "completed", createdAt: fixed.addingTimeInterval(-8 * 60))
        team.messages = [ask, reply]
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.backgroundRoom = false
        preferences.grok.created = true
        // Eve's last reply ran on an OpenAI model, so her seat counts under OpenAI (no setup).
        preferences.lastReplyModels = ["claude": "fixture-claude-model", "codex": "fixture-codex-model", "eve": "openai-codex/fixture-gpt"]
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in SidebarUsageShotsTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        UnifiedSettingsView.revisionForScreenshots = "sidebar-usage-1"

        func detail(_ agent: String, _ windows: [UsageWindow], account: String, at: Date?) -> ConnectionDetail {
            var value = ConnectionDetail(agent: agent, installed: true, signedIn: true, account: account, model: "", effort: "", speed: "", permissions: "", usage: windows, models: [], note: nil, accountStatus: .confirmed)
            value.usageReadAt = at; value.checkedAt = at ?? failedAt
            return value
        }
        // The automatic read is held off (the last try is "now"); readings are put in as a refresh would.
        store.usageAttemptedForTesting(at: Date())
        store.absorbUsageForTesting(detail("claude", [UsageWindow(label: "Weekly", remainingPercent: 18, resetsAt: friday), UsageWindow(label: "5 hours", remainingPercent: 71, resetsAt: fixed.addingTimeInterval(3 * 3600).timeIntervalSince1970)], account: "robin@example.invalid", at: readAt), at: readAt, refresh: true)
        store.absorbUsageForTesting(detail("codex", [UsageWindow(label: "Weekly", remainingPercent: 94, resetsAt: friday), UsageWindow(label: "5 hours", remainingPercent: 97, resetsAt: nil)], account: "robin@example.invalid", at: readAt), at: readAt, refresh: true)
        store.absorbUsageForTesting(detail("eve", [], account: "Local OpenClaw Gateway connected", at: nil), at: readAt, refresh: true)
        store.usageRefreshFailedForTesting(["claude"], at: failedAt)

        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey), savedInterval = defaults.object(forKey: UsageCheckInterval.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey); defaults.set(savedInterval, forKey: UsageCheckInterval.storageKey) }
        defaults.removeObject(forKey: UsageCheckInterval.storageKey)

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is SidebarUsageShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        /// The view flattened onto its window's background, saved as <name>.png (optionally cut to
        /// `crop`, in points from the top left), with the text OCR reads and the flat image.
        func capture(_ view: NSView, _ name: String, crop: CGRect? = nil) -> (lines: [Line], image: CGImage?) {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return ([], nil) }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return ([], nil) }
            let width = image.width, height = image.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return ([], nil) }
            var background = SilkwireTheme.windowNSColor.cgColor
            (view.window?.effectiveAppearance ?? view.effectiveAppearance).performAsCurrentDrawingAppearance {
                background = (view.window?.backgroundColor ?? SilkwireTheme.windowNSColor).usingColorSpace(.sRGB)?.cgColor ?? background
            }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard var flat = context.makeImage() else { return ([], nil) }
            let scale = CGFloat(width) / view.bounds.width
            if let crop, let piece = flat.cropping(to: CGRect(x: crop.minX * scale, y: crop.minY * scale, width: crop.width * scale, height: crop.height * scale)) { flat = piece }
            if let png = NSBitmapImageRep(cgImage: flat).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: flat).perform([request])
            let pointsWide = CGFloat(flat.width) / scale, pointsHigh = CGFloat(flat.height) / scale
            let lines = (request.results ?? []).compactMap { observation -> Line? in
                guard let raw = observation.topCandidates(1).first?.string else { return nil }
                // OCR reads the middle dot as a bullet, "OpenAI" as "OpenAl" and sometimes "SpaceXSI" as "SpacexSI".
                let text = raw.replacingOccurrences(of: "•", with: "·").replacingOccurrences(of: "OpenAl", with: "OpenAI").replacingOccurrences(of: "SpacexSI", with: "SpaceXSI")
                let b = observation.boundingBox
                return Line(text: text, box: CGRect(x: b.minX * pointsWide, y: (1 - b.maxY) * pointsHigh, width: b.width * pointsWide, height: b.height * pointsHigh))
            }
            return (lines, flat)
        }
        func joined(_ lines: [Line]) -> String { lines.map(\.text).joined(separator: " | ") }
        func top(_ lines: [Line], _ text: String) -> CGFloat? { lines.first { $0.text.contains(text) }?.box.minY }
        /// Pixels within `tolerance` of a color (8-bit sRGB), in a flat picture.
        func count(_ image: CGImage?, _ rgb: ThemeRGB, tolerance: Int = 10) -> Int {
            guard let image, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
            let target = [Int(rgb.red * 255), Int(rgb.green * 255), Int(rgb.blue * 255)]
            let perPixel = image.bitsPerPixel / 8, row = image.bytesPerRow
            var hits = 0
            for y in 0..<image.height { for x in 0..<image.width {
                let p = y * row + x * perPixel
                if abs(Int(bytes[p]) - target[0]) <= tolerance && abs(Int(bytes[p + 1]) - target[1]) <= tolerance && abs(Int(bytes[p + 2]) - target[2]) <= tolerance { hits += 1 }
            } }
            return hits
        }
        func mount<V: View>(_ view: V, size: NSSize, appearance: NSAppearance?) -> (SidebarUsageShotWindow, NSHostingView<AnyView>) {
            let host = NSHostingView(rootView: AnyView(view.environment(\.silkwireFixedNow, fixed)))
            host.appearance = appearance
            host.frame = NSRect(origin: .zero, size: size)
            let window = SidebarUsageShotWindow(contentRect: host.bounds, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.appearance = appearance; window.titlebarAppearsTransparent = true
            window.backgroundColor = SilkwireTheme.windowNSColor
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.25) }
            return (window, host)
        }
        func unmount(_ window: NSWindow) { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.2) }

        var taken: [String] = []
        let themes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name, light: Bool)] = [("midnight", .midnight, .darkAqua, false), ("parchment", .parchment, .aqua, true)]
        let roomSize = NSSize(width: 1500, height: 900)
        for (pass, grokReports) in [("", false), ("-all", true)] {
            if grokReports {
                store.absorbUsageForTesting(detail("grok", [UsageWindow(label: "Weekly", remainingPercent: 40, resetsAt: friday)], account: "Signed in", at: readAt), at: readAt, refresh: true)
            }
            for theme in themes {
                let appearance = NSAppearance(named: theme.appearance)
                defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
                NSApplication.shared.appearance = appearance
                pump(0.6)
                let label = theme.name + pass
                let (window, host) = mount(ConversationView(store: store, notifications: CompletionNotifications()), size: roomSize, appearance: appearance)
                if !grokReports { _ = capture(host, "\(theme.name)-room"); taken.append("\(theme.name)-room") }
                let sidebar = capture(host, "\(theme.name)-sidebar\(pass)", crop: CGRect(x: 0, y: 0, width: 300, height: roomSize.height))
                taken.append("\(theme.name)-sidebar\(pass)")
                let lines = sidebar.lines, text = joined(lines)
                print("\(label) sidebar reads: \(text)")
                check(!text.uppercased().contains("SILKWIRE") && !text.contains("Find a Project") && !text.contains("Find words"), "\(label): no wordmark and no Find field or ⌘F hint in the sidebar")
                if let projects = top(lines, "PROJECTS") { check(projects > 104 && projects < 140, "\(label): Projects starts just under the divider Ari sits on (sidebar fix 1; \(Int(projects)) pt down)") }
                else { check(false, "\(label): PROJECTS heading read") }
                check(text.contains("Usage") && text.contains("Anthropic") && text.contains("OpenAI") && text.contains("SpaceXSI"), "\(label): the Usage corner has the three provider rows")
                if let usage = top(lines, "Usage"), let a = top(lines, "Anthropic"), let o = top(lines, "OpenAI"), let x = top(lines, "SpaceXSI") {
                    let order = grokReports ? (usage < a && a < x && x < o) : (usage < a && a < o && o < x)
                    check(order, "\(label): most critical first (Anthropic \(Int(a)), \(grokReports ? "SpaceXSI \(Int(x)), OpenAI \(Int(o))" : "OpenAI \(Int(o)), SpaceXSI \(Int(x))") pt)")
                    let corner = CGRect(x: 0, y: usage - 10, width: 300, height: roomSize.height - usage + 10)
                    _ = capture(host, "\(theme.name)-usage\(pass)", crop: corner)
                    taken.append("\(theme.name)-usage\(pass)")
                } else { check(false, "\(label): Usage rows located (read: \(text))") }
                check(text.contains("Weekly · 18% left · resets Fri") && text.contains("Reading from 1:42 PM") && text.contains("Couldn't refresh · 2:42 PM"),
                      "\(label): Anthropic keeps its 1:42 PM reading, labeled, with \"Couldn't refresh · 2:42 PM\"")
                check(text.contains("Codex") && text.contains("Weekly · 94% left"), "\(label): OpenAI shows Codex's 94% (Eve, also on OpenAI, reported nothing)")
                if grokReports { check(text.contains("Weekly · 40% left") && !text.contains("Not reported"), "\(label): SpaceXSI reports 40%; no row says Not reported") }
                else { check(text.contains("Not reported"), "\(label): SpaceXSI says Not reported") }
                check(text.contains("18%") && text.contains("94%"), "\(label): the percent text is drawn on the bars")
                for provider in UsageProvider.all where grokReports || provider.id != "spacexsi" {
                    let pixels = count(sidebar.image, provider.rgb(light: theme.light))
                    check(pixels > 120, "\(label): \(provider.name)'s bar is drawn in its own color (\(pixels) px)")
                }
                unmount(window)
            }
        }

        // Settings › Teammates: the interval.
        for theme in themes {
            let appearance = NSAppearance(named: theme.appearance)
            defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            pump(0.6)
            SettingsNavigation.shared.show(.teammates, teammate: "all")
            let size = NSSize(width: 1184, height: 1500)
            let (window, host) = mount(UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: size), size: size, appearance: appearance)
            let text = joined(capture(host, "\(theme.name)-settings-teammates").lines)
            taken.append("\(theme.name)-settings-teammates")
            check(text.contains("Check usage every") && text.contains("1 hr (default)") && !text.contains("Sidebar meter") && !text.contains("Show in sidebar"),
                  "\(theme.name) Settings › Teammates: \"Check usage every 1 hr (default)\"; no sidebar meter or pins (read: \(text.prefix(300)))")
            unmount(window)
        }
        NSApplication.shared.appearance = nil
        try (taken.joined(separator: "\n") + "\n").write(to: shots.appendingPathComponent("pictures.txt"), atomically: true, encoding: .utf8)
        print("Pictures in \(shots.path): \(taken.count)")
        print("SidebarUsageShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
