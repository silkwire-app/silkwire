import AppKit
import Foundation
import SwiftUI
import Vision

// Beta setup: plain name disclosure (Jason, Nov 28). Run with --offscreen.
//   1. Fresh setup: no sharing switch, the plain disclosure line, the library ends sharing, no notice.
//   2. Fresh library: Settings › About You shows no sharing switch (and its first edit saves sharing on).
//   3. Existing sharing-on library: no switch, no notice; it connects as before.
//   4. Existing sharing-off library: the notice comes before any connection (the synthetic
//      provider records nothing); Quit leaves nothing connected and the setting unchanged;
//      Continue records the answer once for that library, then connects; the setting stays off;
//      the notice doesn't return. Its setup keeps the hidden choice.
//   5. Opening another library without a restart: an unanswered sharing-off library is held
//      before it connects; an answered one isn't. A library checked again at connect time
//      follows whichever library is open.
//   6. The send path has no check (source), and setup's switch is gone (source).
//   7. Beta intro disclosure (Nov 28): a fresh library with a name AND "A little about you", in
//      JSON and SQLite: the sentence naming both is drawn (Settings, then setup's name step,
//      above the Continue that turns sharing on, before it is pressed) before the synthetic
//      provider receives any payload, and the first payload's introduction is the text that was
//      on screen. Settings shows the sentence on every page where the intro can be edited while
//      shared (fresh, sharing on, and a hidden-name library switched on). The notice's "name and
//      introduction" sentence sits above "Continue despite name exposure".
// Screenshots (light and dark) of setup, Settings and the notice go to
// SILKWIRE_BETA_NAME_SHOTS=<folder>, or a temporary folder. Synthetic libraries and fake
// teammates only; no provider is contacted.

@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

/// Everything one library's synthetic provider was asked to do.
@MainActor final class ProviderLedger {
    /// One clock for every ledger and every disclosure the test sees drawn, so "before" is exact.
    static var clock = 0
    static func tick() -> Int { clock += 1; return clock }
    /// Everything sent to the provider, in order: connect capabilities and each message's text.
    var payloads: [(at: Int, kind: String, text: String)] = []
    var made = 0, connects = 0, bytes = 0, details = 0, attaches = 0
    var any: Int { made + connects + bytes + details + attaches }
    var factory: NativeRoom.Factory { { agent, _ in self.made += 1; return LedgerTransport(agent, ledger: self) } }
    var wiring: BackgroundJobDesk.Wiring {
        BackgroundJobDesk.Wiring(host: { _ in throw BackgroundWorkError.unavailable }, scope: { _, _, _ in throw BackgroundWorkError.unavailable },
                                 attach: { _ in self.attaches += 1 })
    }
}

@MainActor final class LedgerTransport: NativeAgentTransport {
    let agent: String
    let ledger: ProviderLedger
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String, ledger: ProviderLedger) { self.agent = agent; self.ledger = ledger }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        ledger.connects += 1; ledger.bytes += capabilities.utf8.count
        ledger.payloads.append((ProviderLedger.tick(), "connect", capabilities))
        let value = saved ?? ProviderIdentity(id: "synthetic-\(agent)-" + UUID().uuidString); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        ledger.bytes += text.utf8.count + capabilities.utf8.count
        ledger.payloads.append((ProviderLedger.tick(), "send", text + "\n" + capabilities))
        eventHandler?(.delta("Synthetic reply.")); eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {
        ledger.details += 1
        return ConnectionDetail(agent: agent, installed: true, signedIn: true, account: "synthetic account", model: "Provider default", effort: "Provider default", speed: "Provider default",
                                permissions: "Not checked", usage: [], models: [], note: nil, accountStatus: .confirmed)
    }
}

@main struct BetaNameDisclosureTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        func spin(_ n: Int = 3) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        func wait(_ seconds: Double = 10, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            return condition()
        }
        func normalized(_ text: String) -> String { String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        func has(_ text: String, _ phrase: String) -> Bool { text.contains(normalized(phrase)) }

        let files = FileManager.default
        let keep = ProcessInfo.processInfo.environment["SILKWIRE_BETA_NAME_SHOTS"]
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("beta-name-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("BetaNameDisclosure-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        let quitBefore = ConversationStore.nameNoticeQuit
        var quits = 0
        ConversationStore.nameNoticeQuit = { quits += 1 }
        defer {
            if keep == nil { try? files.removeItem(at: shots) }
            try? files.removeItem(at: base)
            AgentBriefing.folderOverride = nil; SetupModel.folderOverride = nil; UserIdentity.invalidate()
            ConversationStore.nameNoticeQuit = quitBefore
        }
        AgentBriefing.usePreferencesBackstop = false

        // MARK: Drawing
        /// The last capture's recognized lines with their boxes (Vision: normalized, origin bottom-left).
        var lastLines: [(text: String, box: CGRect)] = []
        func capture(_ view: NSView, _ name: String, background: NSColor) -> String {
            view.layoutSubtreeIfNeeded(); view.display()
            // Always 2x, whatever screen (or none) the offscreen window lands on: at 1x, OCR
            // drops wrapped lines of small text.
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                             hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return "" }
            rep.size = view.bounds.size
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let drawn = rep.cgImage, let context = CGContext(data: nil, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return "" }
            var fill = background.cgColor
            view.effectiveAppearance.performAsCurrentDrawingAppearance { fill = background.cgColor }
            context.setFillColor(fill); context.fill(CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            guard let image = context.makeImage() else { return "" }
            if !name.isEmpty, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            // Small text in a tall window sits below Vision's default minimum height, and a single
            // pass sometimes drops whole lines it can see: read twice with a low minimum, keep both.
            var lines: [(text: String, box: CGRect)] = []
            let read = (0..<2).map { pass -> String in
                let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
                request.minimumTextHeight = 0.004
                try? VNImageRequestHandler(cgImage: image).perform([request])
                if pass == 0 { lines = (request.results ?? []).compactMap { o in o.topCandidates(1).first.map { ($0.string, o.boundingBox) } } }
                return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
            }.joined(separator: " | ")
            lastLines = lines
            if !name.isEmpty {
                let boxes = lines.map { String(format: "%.4f %.4f %.4f %.4f\t%@", $0.box.minX, $0.box.minY, $0.box.maxX, $0.box.maxY, $0.text) }.joined(separator: "\n")
                try? boxes.write(to: shots.appendingPathComponent(name + ".boxes.txt"), atomically: true, encoding: .utf8)
            }
            if !name.isEmpty { try? read.write(to: shots.appendingPathComponent(name + ".ocr.txt"), atomically: true, encoding: .utf8) }
            return normalized(read)
        }
        let setupBackground = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 0x1C / 255, green: 0x1C / 255, blue: 0x1F / 255, alpha: 1) : NSColor(srgbRed: 0xFA / 255, green: 0xFA / 255, blue: 0xFA / 255, alpha: 1) }
        /// The lines (with boxes) of the last shoot(), light then dark.
        var shotLines: [[(text: String, box: CGRect)]] = []
        /// Light and dark, one fresh host per appearance. Returns the OCR text of both.
        func shoot<V: View>(_ name: String, width: CGFloat, height: CGFloat, background: NSColor = .windowBackgroundColor, dark: (() -> Void)? = nil, light: (() -> Void)? = nil, _ make: () -> V) -> (light: String, dark: String) {
            var out: [String] = []; shotLines = []
            for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                if suffix == "dark" { dark?() } else { light?() }
                let window = NSWindow(contentRect: offscreenRect(width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.orderBack(nil)
                window.appearance = NSAppearance(named: appearance)
                let host = NSHostingView(rootView: make().frame(width: width, height: height))
                host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                window.contentView = host; spin(8)
                out.append(capture(host, name.isEmpty ? "" : name + "-" + suffix, background: background)); shotLines.append(lastLines)
                window.contentView = nil; window.orderOut(nil)
            }
            light?()
            return (out[0], out[1])
        }
        func both(_ shot: (light: String, dark: String), _ phrase: String) -> Bool { has(shot.light, phrase) && has(shot.dark, phrase) }
        /// A line with "AI" in it, matched by the words on each side (OCR reads "AI" as "Al").
        func bothAround(_ shot: (light: String, dark: String), _ line: String) -> Bool {
            line.components(separatedBy: "AI").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.allSatisfy { both(shot, $0) }
        }
        func neither(_ shot: (light: String, dark: String), _ phrase: String) -> Bool { !has(shot.light, phrase) && !has(shot.dark, phrase) }
        // Where things are drawn (Vision boxes: normalized, origin bottom-left, so larger y is higher).
        /// OCR reads "AI" as "Al": compare with that one reading folded back.
        func lineKey(_ text: String) -> String { normalized(text).replacingOccurrences(of: "alproviders", with: "aiproviders") }
        /// The drawn lines that spell `sentence` whole, top to bottom (nil when it isn't drawn whole).
        func sentenceBoxes(_ sentence: String, _ lines: [(text: String, box: CGRect)]) -> [CGRect]? {
            let target = lineKey(sentence)
            let parts = lines.filter { let k = lineKey($0.text); return k.count >= 4 && target.contains(k) }.sorted { $0.box.midY > $1.box.midY }
            for start in parts.indices {
                var joined = "", boxes: [CGRect] = []
                for part in parts[start...] {
                    let k = lineKey(part.text)
                    guard target.hasPrefix(joined + k) else { continue }
                    joined += k; boxes.append(part.box)
                    if joined == target { return boxes }
                }
            }
            return nil
        }
        /// A drawn line that reads exactly `text` (a button title, a field label).
        func lineBox(_ text: String, _ lines: [(text: String, box: CGRect)]) -> CGRect? { lines.first { lineKey($0.text) == lineKey(text) }?.box }
        /// `sentence` is drawn whole, every line of it above `control`, in both light and dark.
        func drawnAbove(_ sentence: String, _ control: String, _ appearances: [[(text: String, box: CGRect)]]) -> Bool {
            appearances.count == 2 && appearances.allSatisfy { lines in
                guard let boxes = sentenceBoxes(sentence, lines), let below = lineBox(control, lines) else { return false }
                return boxes.map(\.minY).min()! > below.maxY
            }
        }

        // MARK: Synthetic libraries
        let name = "Avery Quill"
        /// share: nil = nothing saved yet (a new library); true/false = a saved profile with that choice.
        func library(_ label: String, share: Bool?, acknowledged: Bool = false, teammates: Bool = true) throws -> URL {
            let root = base.appendingPathComponent(label, isDirectory: true)
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            use(root)
            if let share {
                var profile = UserProfile(); profile.preferredName = name; profile.shareIntroduction = share
                try AgentBriefing.save(profile)
            }
            if acknowledged { try BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder) }
            if teammates {
                var project = Project(); project.name = "Synthetic " + label; project.participants = ["claude"]; project.autoPlaceholder = false
                var room = Conversation(); room.projectID = project.id; room.focusedAgent = "claude"; room.recipient = "claude"; room.roomMembers = ["claude"]
                room.messages = [Message(author: ReplyScroll.userAuthor, text: "Earlier synthetic message.", state: "sent"), Message(author: "Claude", text: "Earlier synthetic answer.", state: "completed")]
                var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: WorkspacePreferences())
                workspace.environment = "staging"
                try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            }
            return root
        }
        /// Points the process at this library's About You and Setup folders, as opening it does.
        func use(_ root: URL) {
            AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
            SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
            UserIdentity.invalidate(); SetupModel.shared.reload()
        }
        func open(_ root: URL, _ ledger: ProviderLedger, sqlite: Bool = false) -> ConversationStore {
            let env = WorkspaceEnvironment(staging: true, library: root)
            return ConversationStore(directory: root, transportFactory: ledger.factory, environment: env, workspaceSandbox: env, backgroundJobs: ledger.wiring, sqlite: sqlite)
        }
        /// A relaunch: the library exactly as the last run left it on disk, opened fresh. (A store
        /// keeps its library's lock until it is released, so the copy stands in for the same folder.)
        func relaunch(_ root: URL) throws -> URL {
            let copy = base.appendingPathComponent(root.lastPathComponent + "-relaunch-" + UUID().uuidString.prefix(6), isDirectory: true)
            try files.copyItem(at: root, to: copy)
            try? files.removeItem(at: copy.appendingPathComponent(".conversation.lock"))
            use(copy); return copy
        }
        func profileBytes(_ root: URL) -> Data? { try? Data(contentsOf: root.appendingPathComponent("About You/user-profile.json")) }
        func ackURL(_ root: URL) -> URL { BetaNameDisclosure.acknowledgmentURL(root.appendingPathComponent("About You", isDirectory: true)) }
        func connected(_ store: ConversationStore) -> Bool { wait { !store.connecting && store.seats["claude"]?.state == "connected" } }
        /// Starts the store, asks for every other connection a person or the app can start, and
        /// gives anything that would connect time to do it.
        func startEverything(_ store: ConversationStore) async {
            await store.start()
            store.refreshConnections(); store.connect(); store.recoverAgent("claude"); store.reconnectMember("claude")
            spin(15)
        }
        /// `height`: 720 is the real window; a taller one draws the whole About You form, so every
        /// section (down to "Your story") is in the picture (beta job 1: since the photo and "Context
        /// is King" cards were added above it, "Your story" falls below 720).
        func settingsShot(_ shotName: String, _ store: ConversationStore, height: CGFloat = 720) -> (light: String, dark: String) {
            SettingsNavigation.shared.section = .aboutYou
            // While the notice waits, the Settings scene (NativeSettingsView) shows it instead of any page;
            // otherwise it is the real Settings window, drawn without live checks.
            if store.nameNoticeHeld { return shoot(shotName, width: 940, height: height) { NativeSettingsView(store: store, notifications: CompletionNotifications()) } }
            return shoot(shotName, width: 940, height: height) { UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: CGSize(width: 940, height: height)) }
        }
        /// What Settings drew between "Your introduction" and its first field ("Preferred name").
        func introduction(_ text: String) -> String? {
            guard let start = text.range(of: normalized("Your introduction")), let end = text.range(of: normalized("Preferred name"), range: start.upperBound..<text.endIndex) else { return nil }
            return String(text[start.upperBound..<end.lowerBound])
        }
        func introductionSwitch(_ shot: (light: String, dark: String)) -> Bool? {
            guard let light = introduction(shot.light), let dark = introduction(shot.dark) else { return nil }
            let a = has(light, "Share with agents"), b = has(dark, "Share with agents")
            return a == b ? a : nil
        }
        func roomShot(_ shotName: String, _ store: ConversationStore) -> (light: String, dark: String) {
            shoot(shotName, width: 1240, height: 780, background: SilkwireTheme.windowNSColor,
                  dark: { SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey) },
                  light: { SilkwireDefaults.store.set(ThemeChoice.parchment.rawValue, forKey: ThemeChoice.storageKey) }) {
                ConversationView(store: store, notifications: CompletionNotifications())
            }
        }
        let themeBefore = SilkwireDefaults.store.string(forKey: ThemeChoice.storageKey)
        defer { if let themeBefore { SilkwireDefaults.store.set(themeBefore, forKey: ThemeChoice.storageKey) } else { SilkwireDefaults.store.removeObject(forKey: ThemeChoice.storageKey) } }

        // MARK: 1. Fresh setup
        do {
            let root = try library("fresh-setup", share: nil, teammates: false)
            let ledger = ProviderLedger()
            let store = open(root, ledger)
            check(store.storageError == nil && SetupModel.shared.shouldAutoPresent(store), "fresh: a brand-new synthetic library opens and setup offers itself")
            check(!store.nameNoticeHeld && BetaNameDisclosure.savedSharing(AgentBriefing.systemFolder) == nil, "fresh: nothing saved yet, no notice")
            let driver = OnboardingTestDriver(); OnboardingView.testDriver = driver
            let window = NSWindow(contentRect: offscreenRect(width: 960, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.orderBack(nil)
            let host = NSHostingView(rootView: OnboardingView(store: store, setup: SetupModel.shared))
            host.frame = NSRect(x: 0, y: 0, width: 960, height: 640); window.contentView = host
            check(wait { driver.read != nil }, "fresh: the setup window registered its controls")
            driver.primary!(); spin()
            check(driver.read!().step == .name, "fresh: on the name step")
            driver.setName!("Avery"); spin()
            var shot: [String] = []
            for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                window.appearance = NSAppearance(named: appearance); spin(4)
                shot.append(capture(host, "01-setup-name-" + suffix, background: setupBackground))
            }
            window.appearance = NSAppearance(named: .aqua); spin(2)
            let setupShot = (light: shot[0], dark: shot[1])
            check(both(setupShot, "What should we call you"), "fresh setup: the name step is drawn (light and dark)")
            check(bothAround(setupShot, SetupCopy.nameSharing), "fresh setup: the plain line is shown: \"\(SetupCopy.nameSharing)\"")
            check(neither(setupShot, "Let my teammates use this name") && neither(setupShot, "Only you will see this name"), "fresh setup: no sharing switch")
            check(neither(setupShot, BetaNameDisclosure.setupDetails), "fresh setup (onboarding-picker-1): one plain line says who receives the name and where to change it; no second detail")
            driver.primary!(); spin(4)
            let saved = AgentBriefing.loadProfile()
            check(driver.read!().step == .team && saved.preferredName == "Avery", "fresh setup: the name is saved")
            check(saved.shareIntroduction && BetaNameDisclosure.savedSharing(AgentBriefing.systemFolder) == true && UserIdentity.sharesName && UserIdentity.sharedName == "Avery", "fresh setup: the library ends with sharing ON")
            check(!BetaNameDisclosure.needsNotice(AgentBriefing.systemFolder) && !store.nameNoticeHeld && !files.fileExists(atPath: ackURL(root).path), "fresh setup: no notice, nothing to acknowledge")
            window.contentView = nil; window.orderOut(nil); OnboardingView.testDriver = nil
            store.shutdown()
        }

        // MARK: 2. Fresh library: Settings shows no sharing switch
        do {
            let root = try library("fresh-settings", share: nil, teammates: false)
            let store = open(root, ProviderLedger())
            let shot = settingsShot("02-settings-fresh-library", store, height: 2000)
            check(both(shot, "Your introduction") && bothAround(shot, BetaNameDisclosure.settingsSharedLine), "fresh library Settings: About You says teammates see the preferred name (light and dark)")
            check(neither(shot, BetaNameDisclosure.settingsWarning), "fresh library Settings: no 'isn't fully reliable' line (no switch to warn about)")
            check(introductionSwitch(shot) == false && both(shot, "Your story") && both(shot, "Share with agents"), "fresh library Settings: no switch under Your introduction (Your story keeps its own)")
            check(AgentBriefing.loadProfileForEditing().shareIntroduction, "fresh library Settings: the form starts with the name shared, so a first edit never saves it hidden")
            check(BetaNameDisclosure.savedSharing(AgentBriefing.systemFolder) == nil, "fresh library Settings: opening Settings saved nothing")
            store.shutdown()
        }

        // MARK: 3. Existing sharing-ON library
        do {
            let root = try library("existing-on", share: true)
            let ledger = ProviderLedger()
            let store = open(root, ledger)
            check(store.storageError == nil && !store.nameNoticeHeld, "existing ON: opens with no notice")
            await store.start()
            check(connected(store) && ledger.connects > 0 && ledger.attaches == 1, "existing ON: connects as before (\(ledger.connects) connect, background hosts opened)")
            let shot = settingsShot("03-settings-sharing-on", store)
            check(bothAround(shot, BetaNameDisclosure.settingsSharedLine) && neither(shot, BetaNameDisclosure.settingsWarning), "existing ON Settings: no switch, the plain line instead")
            check(introductionSwitch(shot) == false, "existing ON Settings: Your introduction has no switch")
            let room = roomShot("", store)
            check(neither(room, BetaNameDisclosure.noticeTitle) && neither(room, BetaNameDisclosure.continueTitle), "existing ON: the main window shows no notice")
            check(!files.fileExists(atPath: ackURL(root).path) && AgentBriefing.loadProfile().shareIntroduction, "existing ON: nothing recorded, the setting is unchanged")
            store.shutdown()
        }

        // MARK: 4. Existing sharing-OFF library
        let offRoot = try library("existing-off", share: false)
        let offProfile = profileBytes(offRoot)
        do {
            let ledger = ProviderLedger()
            let store = open(offRoot, ledger)
            check(store.storageError == nil && store.nameNoticeHeld, "existing OFF: the notice is up as the library opens")
            check(ledger.any == 0, "existing OFF: nothing has been asked of the provider before start")
            await startEverything(store)
            check(store.nameNoticeHeld && ledger.made == 0 && ledger.connects == 0 && ledger.bytes == 0 && ledger.details == 0 && ledger.attaches == 0,
                  "REQUIRED existing OFF: before the answer, the synthetic provider records zero connections and zero bytes (made \(ledger.made), connects \(ledger.connects), bytes \(ledger.bytes), account checks \(ledger.details), background hosts \(ledger.attaches))")
            check(store.seats.values.allSatisfy { $0.state != "connected" && $0.state != "connecting" } && !store.connecting, "existing OFF: no seat is connecting or connected")
            let room = roomShot("04-notice-main-window", store)
            check(both(room, BetaNameDisclosure.noticeTitle) && both(room, BetaNameDisclosure.continueTitle) && both(room, "Quit"), "existing OFF: the main window shows the notice with both buttons (light and dark)")
            // The brief's wording, written out here (not read back from the app), so the old copy can't pass.
            let noticeSentence = "This library is set to keep your name and introduction from your teammates. In this Beta version that isn't fully reliable: your name and introduction can still reach your teammates and the AI providers behind them."
            let reliabilityLines = [
                "noticeTitle": (BetaNameDisclosure.noticeTitle, "Hiding your name and introduction isn't fully reliable in this Beta"),
                "noticeBody": (BetaNameDisclosure.noticeBody, noticeSentence),
                "setupHiddenLine": (BetaNameDisclosure.setupHiddenLine, "This library keeps your name and introduction from your teammates. Hiding them isn't fully reliable in this Beta version."),
                "settingsWarning": (BetaNameDisclosure.settingsWarning, "Hiding your name and introduction isn't fully reliable in this Beta version."),
                "heldStatus": (BetaNameDisclosure.heldStatus, "Waiting for your answer about your name and introduction. Nothing has connected."),
            ]
            for (key, pair) in reliabilityLines.sorted(by: { $0.key < $1.key }) {
                check(pair.0 == pair.1, "REQUIRED intro: the notice and reliability lines say \"your name and introduction\" (\(key): \"\(pair.0)\")")
            }
            check(drawnAbove(noticeSentence, BetaNameDisclosure.continueTitle, shotLines), "REQUIRED intro: over the main window too, the \"name and introduction\" sentence is above the button (light and dark)")
            let alone = shoot("05-notice", width: 600, height: 380, background: setupBackground) { ZStack { SetupColors.panel; BetaNameNoticeView(store: store) } }
            check(both(alone, "isn't fully reliable") && both(alone, "Details") && neither(alone, BetaNameDisclosure.noticeDetails[0]), "existing OFF: the notice explains the Beta limit; its detail is folded away behind the standard fold-out")
            check(drawnAbove(noticeSentence, BetaNameDisclosure.continueTitle, shotLines),
                  "REQUIRED intro: the notice's \"name and introduction\" sentence is drawn whole above \"\(BetaNameDisclosure.continueTitle)\" (light and dark): \"\(noticeSentence)\"")
            check(drawnAbove(BetaNameDisclosure.noticeTitle, BetaNameDisclosure.continueTitle, shotLines), "intro: the notice title \"\(BetaNameDisclosure.noticeTitle)\" is above the button too")
            check(BetaNameDisclosure.continueTitle == "Continue despite name exposure", "intro: the button label stays \"Continue despite name exposure\"")
            let settings = settingsShot("06-settings-while-notice-waits", store)
            check(both(settings, BetaNameDisclosure.noticeTitle) && neither(settings, "Your introduction"), "existing OFF: Settings asks the same question first")
            check(ledger.any == 0, "existing OFF: drawing the window and Settings contacted nothing")

            // Quit
            store.quitForNameNotice(); spin(4)
            check(quits == 1, "Quit: closes the app (the app's quit action ran)")
            check(ledger.any == 0 && store.seats.values.allSatisfy { $0.state != "connected" }, "REQUIRED Quit: zero connections")
            check(profileBytes(offRoot) == offProfile && BetaNameDisclosure.savedSharing(AgentBriefing.systemFolder) == false && !files.fileExists(atPath: ackURL(offRoot).path), "REQUIRED Quit: the setting is unchanged and nothing is recorded")
            store.shutdown()
        }
        let afterQuit = try relaunch(offRoot)
        do {
            // After Quit, the next launch asks again.
            let ledger = ProviderLedger()
            let store = open(afterQuit, ledger)
            check(store.storageError == nil && store.nameNoticeHeld, "existing OFF, relaunched after Quit: the notice repeats until answered")
            await store.start(); spin(10)
            check(ledger.any == 0, "existing OFF, relaunched: still nothing connected before the answer")

            // Continue despite name exposure
            store.acknowledgeNameNotice()
            check(!store.nameNoticeHeld && files.fileExists(atPath: ackURL(afterQuit).path), "Continue: the answer is recorded for this library")
            check(connected(store) && ledger.connects > 0 && ledger.attaches == 1, "Continue: then connections start (connect \(ledger.connects), background hosts opened once)")
            check(profileBytes(afterQuit) == offProfile && AgentBriefing.loadProfile().shareIntroduction == false && !UserIdentity.sharesName, "REQUIRED Continue: the setting stays OFF (profile file byte for byte)")
            let record = try? Data(contentsOf: ackURL(afterQuit))
            let decoded = record.flatMap { try? JSONDecoder().decode(BetaNameDisclosure.Acknowledgment.self, from: $0) }
            check(decoded?.answer == BetaNameDisclosure.continueTitle && decoded.map { !$0.at.isEmpty } == true, "Continue: the record says what was answered and when")
            let keys = record.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }.map { $0.keys.sorted() }
            check(keys == ["answer", "at"] && decoded?.answer == "Continue despite name exposure", "intro: the acknowledgment record is unchanged in shape (answer, at) and wording")
            store.shutdown()
        }
        do {
            let answeredRoot = try relaunch(afterQuit)
            let before = try? Data(contentsOf: ackURL(answeredRoot))
            let stamp = (try? files.attributesOfItem(atPath: ackURL(answeredRoot).path)[.modificationDate]) as? Date
            let ledger = ProviderLedger()
            let store = open(answeredRoot, ledger)
            check(store.storageError == nil && !store.nameNoticeHeld, "existing OFF, answered: the notice doesn't return on the next launch")
            await store.start()
            check(connected(store), "existing OFF, answered: connects at once")
            try BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
            let after = try? Data(contentsOf: ackURL(answeredRoot))
            let stampAfter = (try? files.attributesOfItem(atPath: ackURL(answeredRoot).path)[.modificationDate]) as? Date
            check(before != nil && before == after && stamp == stampAfter, "REQUIRED: the answer is recorded once (relaunching or answering again never rewrites it)")
            let shot = settingsShot("07-settings-sharing-off", store)
            check(both(shot, BetaNameDisclosure.settingsWarning), "existing OFF Settings: the switch carries \"\(BetaNameDisclosure.settingsWarning)\"")
            check(introductionSwitch(shot) == true, "existing OFF Settings: Your introduction keeps its switch")
            check(AgentBriefing.loadProfile().shareIntroduction == false && profileBytes(answeredRoot) == offProfile, "existing OFF: the setting is still OFF")
            store.shutdown()
        }
        do {
            // Setup reopened on a sharing-off library keeps its choice and says so.
            let root = try library("existing-off-setup", share: false, acknowledged: true, teammates: false)
            // Setup was left on its name step (a named library otherwise resumes past it).
            check(SetupModel.shared.update { $0.resumeStep = "name" }, "existing OFF setup: setup saved on its name step")
            let store = open(root, ProviderLedger())
            let driver = OnboardingTestDriver(); OnboardingView.testDriver = driver
            let window = NSWindow(contentRect: offscreenRect(width: 960, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.orderBack(nil)
            let host = NSHostingView(rootView: OnboardingView(store: store, setup: SetupModel.shared))
            host.frame = NSRect(x: 0, y: 0, width: 960, height: 640); window.contentView = host
            _ = wait { driver.read != nil }
            check(driver.read?().step == .name, "existing OFF setup: on the name step")
            driver.setName?("Avery Q"); spin()
            var shot: [String] = []
            for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                window.appearance = NSAppearance(named: appearance); spin(4)
                shot.append(capture(host, "08-setup-name-existing-off-" + suffix, background: setupBackground))
            }
            window.appearance = NSAppearance(named: .aqua); spin(2)
            check(has(shot[0], "isn't fully reliable") && has(shot[1], "isn't fully reliable") && !has(shot[0], "will see the name and the") && has(shot[0], "keeps your name and introduction") && has(shot[1], "keeps your name and introduction"), "existing OFF setup: says the library keeps the name hidden and that hiding isn't fully reliable")
            check(!has(shot[0], "Let my teammates use this name"), "existing OFF setup: no switch")
            driver.primary?(); spin(4)
            check(AgentBriefing.loadProfile().preferredName == "Avery Q" && AgentBriefing.loadProfile().shareIntroduction == false, "existing OFF setup: saving the name keeps the hidden choice (never changed silently)")
            window.contentView = nil; window.orderOut(nil); OnboardingView.testDriver = nil
            store.shutdown()
        }

        // MARK: 5. Opening another library without a restart
        do {
            let onRoot = try library("switch-on", share: true)
            let unanswered = try library("switch-off-unanswered", share: false)
            let answered = try library("switch-off-answered", share: false, acknowledged: true)
            use(onRoot)
            let onLedger = ProviderLedger()
            let first = open(onRoot, onLedger)
            await first.start()
            check(connected(first) && onLedger.connects > 0, "switch: the first library (sharing on) is connected")
            // The open library changes in this same process.
            use(unanswered)
            let heldLedger = ProviderLedger()
            let second = open(unanswered, heldLedger)
            check(second.storageError == nil && second.nameNoticeHeld, "REQUIRED switch: an unanswered sharing-off library shows the notice as it opens")
            await startEverything(second)
            check(heldLedger.any == 0 && second.nameNoticeHeld, "REQUIRED switch: it doesn't connect before the answer (provider records \(heldLedger.any))")
            second.acknowledgeNameNotice()
            check(connected(second) && heldLedger.connects > 0, "switch: once answered, it connects")
            use(answered)
            let answeredLedger = ProviderLedger()
            let third = open(answered, answeredLedger)
            check(third.storageError == nil && !third.nameNoticeHeld, "REQUIRED switch: an answered sharing-off library opens with no notice")
            await third.start()
            check(connected(third), "switch: the answered library connects at once")
            // A connection asked for later reads whichever library is open now.
            let laterLedger = ProviderLedger()
            let late = try library("switch-late", share: true)
            let later = open(late, laterLedger)
            check(!later.nameNoticeHeld, "switch: a sharing-on library opens with no notice")
            let lateOff = try library("switch-late-off", share: false)
            use(lateOff)
            await later.start(); spin(8)
            check(later.nameNoticeHeld && laterLedger.made == 0 && laterLedger.connects == 0 && laterLedger.bytes == 0 && laterLedger.details == 0, "switch: when the open library changes to an unanswered sharing-off one before connecting, the connection waits for the notice")
            for store in [first, second, third, later] { store.shutdown() }
        }

        // MARK: 7. Beta intro disclosure: a fresh library with a name AND an introduction
        // Written out (not read back from the app), so a change to the copy fails here.
        let sentence = "Your teammates (and the AI providers behind them) will see the name and the 'A little about you' text you enter in Silkwire."
        check(BetaNameDisclosure.sharingLine == sentence && BetaNameDisclosure.settingsSharedLine == sentence,
              "intro: Settings uses one sentence naming both: \"\(sentence)\"")
        // onboarding-picker-1: setup's name screen has its own sentence (Jason's brief). Beta 14
        // onboarding polish: setup hasn't asked for an introduction, so it names the name only.
        let setupSentence = SetupCopy.nameSharing
        check(setupSentence.contains("name") && !setupSentence.contains("About you") && setupSentence.contains("model providers receive"), "intro: setup's sentence names the name and the model providers, not an About you text setup never asked for")
        let intro = "Synthetic intro: I fly model rockets on weekends and like short, plain answers."
        /// The "A little about you" line a payload carries (nil when it carries none).
        func payloadIntro(_ text: String) -> String? {
            guard let range = text.range(of: "**A little about you:** ") else { return nil }
            return String(text[range.upperBound...].prefix { $0 != "\n" })
        }
        /// Settings › About You, both appearances, recording when the sentence was seen drawn.
        func settingsDisclosure(_ shotName: String, _ store: ConversationStore, _ label: String) -> (seen: Int, shot: (light: String, dark: String)) {
            let shot = settingsShot(shotName, store)
            let lines = shotLines
            let seen = ProviderLedger.tick()
            check(drawnAbove(sentence, "A little about you", lines) && drawnAbove(sentence, "Preferred name", lines),
                  "REQUIRED \(label): Settings › About You draws the sentence whole, above the name and intro fields (light and dark)")
            check(introductionSwitch(shot) == false, "\(label): Settings › About You has no switch under Your introduction")
            return (seen, shot)
        }
        for (sqlite, introFirst) in [(false, true), (false, false), (true, true), (true, false)] {
            let kind = sqlite ? "SQLite" : "JSON"
            let order = introFirst ? "intro typed in Settings before setup" : "intro typed in Settings after setup"
            let label = "fresh name+intro, \(kind), \(order)"
            let tag = "\(sqlite ? "sqlite" : "json")-\(introFirst ? "intro-first" : "setup-first")"
            let root = try library("fresh-intro-" + tag, share: nil, teammates: false)
            let ledger = ProviderLedger()
            let store = open(root, ledger, sqlite: sqlite)
            check(store.storageError == nil && !store.nameNoticeHeld && BetaNameDisclosure.savedSharing(AgentBriefing.systemFolder) == nil, "\(label): a brand-new library, nothing saved, no notice")
            var disclosures: [Int] = []
            /// Types the intro the way the About You form saves it (the form's own load and save).
            func typeIntro() throws {
                var profile = AgentBriefing.loadProfileForEditing(); profile.about = intro
                try AgentBriefing.save(profile)
                let shown = settingsShot("13-settings-intro-typed-" + tag, store)
                check(has(shown.light, intro) && has(shown.dark, intro) && bothAround(shown, sentence), "\(label): Settings shows the typed intro under the sentence naming it (light and dark)")
                disclosures.append(ProviderLedger.tick())
            }
            if introFirst {
                let first = settingsDisclosure("09-settings-fresh-intro-" + tag, store, label)
                disclosures.append(first.seen)
                check(ledger.payloads.isEmpty, "\(label): nothing has been sent when Settings shows the sentence")
                try typeIntro()
                check(BetaNameDisclosure.savedSharing(AgentBriefing.systemFolder) == true && AgentBriefing.loadProfile().about == intro, "\(label): the intro is saved, shared (the form starts shared on a new library)")
            }

            // Setup, from the start. The official tools count as installed (nothing on this Mac is looked up).
            OnboardingView.testInstalled = { _ in true }
            defer { OnboardingView.testInstalled = nil }
            let driver = OnboardingTestDriver(); OnboardingView.testDriver = driver
            let window = NSWindow(contentRect: offscreenRect(width: 960, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.orderBack(nil)
            let host = NSHostingView(rootView: OnboardingView(store: store, setup: SetupModel.shared))
            host.frame = NSRect(x: 0, y: 0, width: 960, height: 640); window.contentView = host
            check(wait { driver.read != nil }, "\(label): setup opened")
            if driver.read!().step == .welcome { driver.primary!(); spin() }
            check(driver.read!().step == .name, "\(label): setup is on its name step")
            driver.setName!("Avery"); spin()
            var nameShots: [String] = [], nameLines: [[(text: String, box: CGRect)]] = []
            for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                window.appearance = NSAppearance(named: appearance); spin(4)
                nameShots.append(capture(host, "10-setup-name-intro-\(tag)-" + suffix, background: setupBackground)); nameLines.append(lastLines)
            }
            window.appearance = NSAppearance(named: .aqua); spin(2)
            let setupSeen = ProviderLedger.tick(); disclosures.append(setupSeen)
            let sharingBefore = BetaNameDisclosure.savedSharing(AgentBriefing.systemFolder)
            check(drawnAbove(setupSentence, "Continue", nameLines), "REQUIRED \(label): setup's name step draws the sentence whole ABOVE Continue, before Continue is pressed (light and dark)")
            check(driver.read!().primaryTitle == "Continue" && driver.read!().primaryEnabled, "\(label): Continue is the control that saves the name (and, on a new library, sharing)")
            check(ledger.payloads.isEmpty && ledger.connects == 0, "\(label): nothing has been sent to a teammate when setup shows the sentence")
            if !introFirst { check(sharingBefore == nil, "\(label): sharing hasn't begun before Continue is pressed (nothing saved yet)") }
            driver.primary!(); spin(4)
            check(driver.read!().step == .team && BetaNameDisclosure.savedSharing(AgentBriefing.systemFolder) == true && AgentBriefing.loadProfile().preferredName == "Avery", "\(label): Continue saved the name, sharing on")
            check(ledger.details == 0, "discovery does not inspect accounts")
            if !driver.read!().picks.contains(.claude) { driver.toggle!(.claude) }
            driver.primary!(); spin(4)                                   // Add a teammate: Continue
            check(wait { driver.read!().step == .connect }, "\(label): Connect step")
            driver.setUp!(.claude)
            check(wait { driver.read!().states[.claude]?.isReady == true }, "explicit setup confirms Claude")
            check(ledger.payloads.allSatisfy { payloadIntro($0.text) == nil && !$0.text.contains(intro) }, "\(label): setup's account checks carried no introduction")
            driver.primary!(); spin(4)                                   // Connect: Continue (to step 5)
            check(driver.read!().step == .project, "\(label): step 5 of 5, Your project (optional)")
            driver.primary!(); spin(6)                                   // Step 5: Start chatting
            window.contentView = nil; window.orderOut(nil); OnboardingView.testDriver = nil
            check(SetupModel.shared.state.completed, "\(label): setup finished")
            let databases = (files.enumerator(atPath: root.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".sqlite") }
            check(sqlite ? !databases.isEmpty : databases.isEmpty, "\(label): the library is stored as \(kind) (\(databases.isEmpty ? "no database" : databases.joined(separator: ", ")))")
            let project = store.activeProject
            check(project.map { AgentBriefing.sharedProjects().contains($0.id) } == true, "\(label): the first Project receives the introduction (as at 237403a)")
            if !introFirst {
                let after = settingsDisclosure("09-settings-fresh-intro-" + tag, store, label)
                disclosures.append(after.seen)
                check(ledger.payloads.allSatisfy { !$0.text.contains(intro) }, "\(label): nothing carrying an intro has been sent when Settings shows the sentence")
                try typeIntro()
            }
            check(wait(20) { !store.connecting && store.seats["claude"]?.state == "connected" }, "\(label): Claude connects in the first room")
            check(store.conversation.draft.isEmpty && ledger.payloads.allSatisfy { $0.kind != "send" }, "\(label): opening the room sent nothing and wrote no draft (onboarding-picker-1)")
            store.setDraft("Hi Claude, I'm Avery!", for: store.conversation.id)
            store.send()
            check(wait(15) { ledger.payloads.contains { $0.kind == "send" } }, "\(label): the greeting reached the synthetic teammate")
            let firstSend = ledger.payloads.first { $0.kind == "send" }
            let firstIntro = ledger.payloads.first { payloadIntro($0.text) != nil || $0.text.contains(intro) }
            let lastDisclosure = disclosures.max() ?? .max
            check(ledger.payloads.first.map { $0.at > setupSeen && $0.at > (disclosures.min() ?? .max) } == true,
                  "REQUIRED \(label): the sentence naming both was drawn before the first synthetic payload (drawn at \(disclosures), first payload at \(ledger.payloads.first?.at ?? -1))")
            check(firstIntro != nil && firstIntro?.at == firstSend?.at && firstIntro!.at > lastDisclosure,
                  "REQUIRED \(label): the first payload carrying the intro is the first message, after every disclosure was drawn")
            check(firstSend.flatMap { payloadIntro($0.text) } == intro, "REQUIRED \(label): that payload's \"A little about you\" is exactly the text that was disclosed on screen")
            check(firstSend?.text.contains("**Preferred name:** Avery") == true, "\(label): and it carries the name, as disclosed")
            store.shutdown()
        }

        // Every Settings page where the intro can be edited while it's shared shows the sentence.
        do {
            // A hidden-name library (answered) switched ON on the page: the intro is now shared and editable.
            let root = try library("off-switched-on", share: false, acknowledged: true)
            let store = open(root, ProviderLedger())
            SettingsNavigation.shared.section = .aboutYou
            var shots: [String] = [], lines: [[(text: String, box: CGRect)]] = [], clicked = false, switchKinds: [String] = []
            let window = NSWindow(contentRect: offscreenRect(width: 940, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.orderBack(nil)
            let host = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: CGSize(width: 940, height: 720)).frame(width: 940, height: 720))
            host.frame = NSRect(x: 0, y: 0, width: 940, height: 720); window.contentView = host; spin(8)
            _ = capture(host, "", background: .windowBackgroundColor)
            let beforeLines = lastLines
            check(sentenceBoxes(sentence, beforeLines) == nil && has(normalized(beforeLines.map(\.text).joined()), BetaNameDisclosure.settingsWarning), "hidden-name Settings (switch off): the warning, not the sharing sentence")
            /// Every switch drawn, top first (window coordinates: larger y is higher).
            func switches(_ view: NSView) -> [NSView] {
                view.subviews.flatMap { sub -> [NSView] in
                    let isSwitch = sub is NSSwitch || ((sub as? NSButton).map { button in (button.cell as? NSButtonCell).map { _ in button.accessibilityRole() == .checkBox } ?? false } ?? false)
                    return (isSwitch ? [sub] : []) + switches(sub)
                }
            }
            /// Presses the top switch (Your introduction): as a view when there is one, else as an
            /// accessibility element, else with a mouse click where it is drawn. Returns how it was found.
            func pressIntroductionSwitch(_ drawn: [(text: String, box: CGRect)]) -> [String]? {
                let found = switches(host).filter { !$0.isHiddenOrHasHiddenAncestor }.sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
                if let first = found.first {
                    if let control = first as? NSControl { control.performClick(nil) } else { _ = first.accessibilityPerformPress() }
                    return found.map { String(describing: type(of: $0)) }
                }
                // On macOS 27 a SwiftUI Toggle here is drawn without an NSSwitch view (beta job 1), so
                // find it as people's assistive tools do: the accessibility switch, top first.
                func accessibleSwitches(_ element: Any, depth: Int = 0) -> [NSAccessibilityProtocol] {
                    guard depth < 40, let node = element as? NSAccessibilityProtocol else { return [] }
                    let here = node.accessibilityRole() == .checkBox && node.isAccessibilityElement() ? [node] : []
                    return here + (node.accessibilityChildren() ?? []).flatMap { accessibleSwitches($0, depth: depth + 1) }
                }
                let accessible = accessibleSwitches(host).sorted { $0.accessibilityFrame().maxY > $1.accessibilityFrame().maxY }
                if let first = accessible.first(where: { ($0.accessibilityLabel() ?? "") == "Share with agents" }) ?? accessible.first {
                    return first.accessibilityPerformPress() ? accessible.map { "AX " + ($0.accessibilityLabel() ?? "?") } : nil
                }
                // Offscreen it is exposed neither way: click it as a person does. The switch sits on the
                // top "Share with agents" row (Your introduction), at the card's trailing edge. Vision's box
                // is bottom-left based, like the window; the hosting view is flipped, so the point is given
                // in window terms directly (the view fills the window from its origin).
                guard let row = drawn.filter({ lineKey($0.text).contains(normalized("Share with agents")) }).max(by: { $0.box.midY < $1.box.midY }) else { return nil }
                let point = NSPoint(x: host.bounds.width - 68, y: row.box.midY * host.bounds.height)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                        window.sendEvent(event)
                    }
                    spin(1)
                }
                return ["mouse click at \(Int(point.x)),\(Int(point.y))"]
            }
            if let kinds = pressIntroductionSwitch(beforeLines) { switchKinds = kinds; clicked = true }
            spin(10)
            let after = switches(host).filter { !$0.isHiddenOrHasHiddenAncestor }.sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
            let states = after.map { view -> String in (view as? NSSwitch).map { "\($0.state.rawValue)" } ?? (view as? NSButton).map { "b\($0.state.rawValue)" } ?? "?" }
            // Offscreen, this page's switch keeps drawing its knob where it started (a bare SwiftUI Toggle
            // doesn't): the state below, the saved profile and the sentence (drawn only while the switch
            // is on) are the proof that it is on; the picture's knob is not.
            check(clicked && wait(3) { AgentBriefing.loadProfile().shareIntroduction }, "hidden-name Settings: the Your introduction switch was turned on (switches top to bottom: \(switchKinds); states after: \(states))")
            for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                window.appearance = NSAppearance(named: appearance); spin(4)
                shots.append(capture(host, "11-settings-hidden-switched-on-" + suffix, background: .windowBackgroundColor)); lines.append(lastLines)
            }
            window.appearance = NSAppearance(named: .aqua); spin(2)
            check(drawnAbove(sentence, "Preferred name", lines) && drawnAbove(sentence, "A little about you", lines), "REQUIRED hidden-name library switched on in Settings: the sentence is drawn above the name and intro fields (light and dark)")
            check(has(shots[0], "Share with agents") && has(shots[0], BetaNameDisclosure.settingsWarning), "hidden-name library switched on: the switch and its Beta warning stay until the page is left")
            check(shots.allSatisfy { has($0, BetaNameDisclosure.settingsWarning) }, "appearance changes preserve the introduction sharing warning in both modes")
            _ = capture(host, "", background: .windowBackgroundColor)
            _ = pressIntroductionSwitch(lastLines)
            check(wait(3) { !AgentBriefing.loadProfile().shareIntroduction }, "after light-dark-light without navigation, the introduction sharing switch still undoes the saved choice")
            window.contentView = nil; window.orderOut(nil)
            store.shutdown()
        }
        do {
            // A library that already shares (no switch): the sentence above the fields.
            let root = try library("on-settings-intro", share: true)
            let store = open(root, ProviderLedger())
            let shot = settingsDisclosure("12-settings-sharing-on-intro", store, "existing ON")
            check(both(shot.shot, "A little about you"), "existing ON Settings: the intro field is on the same page")
            store.shutdown()
        }

        // MARK: 6. Source checks
        func source(_ file: String) -> String { (try? String(contentsOfFile: "Sources/Silkwire/" + file, encoding: .utf8)) ?? "" }
        func body(_ signature: String, in text: String) -> String? {
            guard let start = text.range(of: signature + " {") else { return nil }
            var depth = 0, index = text.index(before: start.upperBound)
            let open = index
            while index < text.endIndex {
                if text[index] == "{" { depth += 1 } else if text[index] == "}" { depth -= 1; if depth == 0 { return String(text[text.index(after: open)..<index]) } }
                index = text.index(after: index)
            }
            return nil
        }
        let store = source("ConversationStore.swift")
        let sendBody = body("    func send()", in: store) ?? ""
        check(!sendBody.isEmpty && !sendBody.contains("nameNotice") && !sendBody.contains("BetaNameDisclosure"), "source: the store's send has no name-notice check")
        for file in ["NativeRoom.swift", "AgentTransport.swift", "NativeClaudeTransport.swift", "NativeCodexTransport.swift", "NativeEveTransport.swift", "NativeGrokTransport.swift", "RoomWriteRouter.swift", "RoomOwner.swift"] {
            let text = source(file)
            check(!text.isEmpty && !text.contains("nameNotice") && !text.contains("BetaNameDisclosure"), "source: \(file) (the send path) has no name-notice check")
        }
        let all = ((try? files.contentsOfDirectory(atPath: "Sources/Silkwire")) ?? []).filter { $0.hasSuffix(".swift") }.map(source).joined()
        check(!all.contains("Toggle(\"Let my teammates use this name\""), "source: setup's sharing switch is gone")
        // Four since a21aa001 (Dec 2) added the Usage corner's own read, which also waits for the notice.
        check(store.components(separatedBy: "if holdsForNameNotice()").count - 1 == 4, "source: the store holds exactly its four provider starts (room connect, account check, usage read, background hosts)")

        print("BetaNameDisclosureTests: \(checks) checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
