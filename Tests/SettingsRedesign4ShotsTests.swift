import AppKit
import Foundation
import SwiftUI
import Vision

// Settings redesign 4: Settings › Teammates (overview and teammate pages) and the room Team panel.
// Draws every GOAL state (01–14, 22–24) offscreen at the GOAL sizes, reads each picture back with
// on-device OCR, and checks the rules: square = account, round = one room; Settings never says
// "this room"; unwired controls say so; the stuck-reply rule (10 quiet minutes); one-on-ones
// belong to their one teammate; New session in this room sets aside one session only.
// Fixture library and fixture connector reports (marked as fixtures); no provider is contacted.
// SILKWIRE_SETTINGS_SHOTS=<folder> receives the PNGs (content only; the sheet script adds the
// 28-point title bar). Without it, pictures and what OCR read go to <checkout>/output/sr4-shots when
// the runner names the checkout, otherwise to a temporary folder that is deleted.

@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

@MainActor final class ShotsComputerDriver: ComputerDriving {
    var backendName = "fixture"
    var lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "Fixture", bundleID: "fixture", windowTitle: "Fixture") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("fixture driver captures nothing") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { [:] }
}

/// No helper process and no account check (Polish 4): the default transport started the real
/// helper when the room was drawn, and its account check replaced the fixture reports between the
/// dark and light passes.
@MainActor private final class ShotsSilentTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-sr4-shots-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Shots fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

@main struct SettingsRedesign4ShotsTests {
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
        func normalized(_ text: String) -> String { String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        func has(_ text: String, _ phrase: String) -> Bool { text.contains(normalized(phrase)) }
        // Kept in the checkout's output/ when the runner names the checkout (the sealed launcher
        // allows writes there), so a failed check can be looked at.
        let keep = ProcessInfo.processInfo.environment["SILKWIRE_SETTINGS_SHOTS"]
            ?? ProcessInfo.processInfo.environment["SILKWIRE_SOURCE_CHECKOUT"].map { $0 + "/output/sr4-shots" }
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("sr4-shots-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? FileManager.default.removeItem(at: shots) } }

        /// Draws the view on the theme's window color, saves it, and returns what OCR reads.
        func save(_ view: NSView, _ name: String) -> String {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "" }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let drawn = rep.cgImage, let context = CGContext(data: nil, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return "" }
            // The real window paints the theme's window color behind everything (WindowChrome).
            var background = SilkwireTheme.windowNSColor.cgColor
            view.effectiveAppearance.performAsCurrentDrawingAppearance { background = SilkwireTheme.windowNSColor.cgColor }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            guard let image = context.makeImage() else { return "" }
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let read = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            try? read.joined(separator: "\n").write(to: shots.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
            return normalized(read.joined(separator: " "))
        }

        // MARK: Rules that need no drawing
        check(TeammateSummary.rooms([]).text == "In no rooms yet", "a teammate in no room says so")
        let collabID = UUID(), eveID = UUID()
        let quiet = TeammateRoomStatus(id: collabID, title: "Collaboration", marker: .quiet(minutes: 12), override: .init())
        let ready = TeammateRoomStatus(id: eveID, title: "Eve", marker: .ready, override: .init())
        check(TeammateSummary.rooms([ready, quiet]).text == "No new output in Collaboration", "a quiet reply is said first, in plain words, without 'this room'")
        check(TeammateSummary.rooms([ready, TeammateRoomStatus(id: collabID, title: "Collaboration", marker: .ready, override: .init())]).text == "Ready in 2 rooms", "two ready rooms read 'Ready in 2 rooms'")
        check(TeammateSummary.rooms([TeammateRoomStatus(id: collabID, title: "A", marker: .off, override: .init()), TeammateRoomStatus(id: eveID, title: "B", marker: .off, override: .init())]).text == "Off in all 2 rooms", "off everywhere reads 'Off in all 2 rooms'")
        check(TeammateRoomMarker.quiet(minutes: 12).needsAttention && TeammateRoomMarker.unconfirmed.needsAttention && !TeammateRoomMarker.replying.needsAttention && !TeammateRoomMarker.ready.needsAttention, "quiet 10+ min and unconfirmed need attention; replying and ready don't")
        check(TeammateRoomMarker.quietAfter == 600, "the quiet threshold is 10 minutes (Jason, Nov 21)")
        check(!TeammateAccountMarker.notChecked.needsAttention && TeammateAccountMarker.needsSignIn.needsAttention, "an unchecked account isn't a fault; a signed-out one is")
        var own = RoomTeammateSetting(); own.effort = "max"
        check(TeammateSummary.followed([ready, TeammateRoomStatus(id: collabID, title: "C", marker: .ready, override: own)]) == "Followed in 1 of 2 rooms. 1 room has its own choice.", "a room's own choice is counted as its own")
        // Polish 1 (7b3800d) made this column "Last reply" only; Polish 4 keeps the model there and nowhere in chat.
        check(TeammateDirectory.modelColumn("eve") == "" && TeammateDirectory.modelColumn("grok") == "" && TeammateDirectory.modelColumn("claude", lastReply: "fixture-claude-model") == "Last reply: fixture-claude-model",
              "overview model column: only the model a teammate's last reply ran, blank before any reply")
        // New session in this room: one teammate's identity in one room, and NativeRoom honors "fresh".
        var room = Conversation()
        room.identities["eve"] = ProviderIdentity(id: "agent:main:x", started: true, sessionEpoch: 2)
        room.identities["claude"] = ProviderIdentity(id: "claude-session", started: true)
        SessionNarrowing.resetOne(&room, agent: "eve")
        check(room.identities["eve"]?.id == "" && room.identities["eve"]?.sessionEpoch == 3 && room.identities["claude"]?.id == "claude-session", "New session: Eve gets a new session number; Claude's session is untouched")
        SessionNarrowing.resetOne(&room, agent: "claude")
        check(room.identities["claude"] == nil && room.messages.isEmpty, "New session: Claude's saved session is set aside; no access notice is posted by the reset itself")
        let nativeRoom = (try? String(contentsOfFile: "Sources/Silkwire/NativeRoom.swift", encoding: .utf8)) ?? ""
        check(nativeRoom.contains(#"value["fresh"] as? Bool == true ? requested : (requested ?? previous.identity)"#), "NativeRoom reconnects a fresh session without falling back to the old identity")

        // MARK: Fixture library: one Project, a team room and four one-on-ones.
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://hedy.synthetic.invalid/")
        RemoteOpenClawCatalog.records = [hedy]
        let project = UUID(), collaboration = UUID(), eveRoom = UUID(), claudeRoom = UUID(), codexRoom = UUID(), grokRoom = UUID()
        let team = ["eve", "claude", "codex", "grok", hedy.agent]
        func roomJSON(_ id: UUID, _ title: String, focused: String?) -> [String: Any] {
            var value: [String: Any] = ["id": id.uuidString, "title": title, "projectID": project.uuidString, "messages": [], "draft": "", "draftAttachments": [],
                                        "identities": [:], "createdAt": 816879644.0, "updatedAt": 816879644.0, "unread": false, "archived": false,
                                        "recipient": focused ?? "team"]
            if let focused { value["focusedAgent"] = focused; value["roomMembers"] = [focused] } else { value["roomMembers"] = team; value["remoteParticipants"] = [hedy.agent] }
            return value
        }
        var claudeOne = roomJSON(claudeRoom, "Claude", focused: "claude")
        claudeOne["teamOverrides"] = ["claude": ["effort": "max"]]
        let library: [String: Any] = [
            "version": 5, "activeID": collaboration.uuidString,
            "projects": [["id": project.uuidString, "name": "Silkwire", "autoPlaceholder": false, "participants": ["eve", "claude", "codex", "grok"], "color": "violet", "icon": "spider", "expanded": true, "accessVerifications": [:]]],
            "conversations": [roomJSON(collaboration, "Collaboration", focused: nil), roomJSON(grokRoom, "Grok", focused: "grok"), claudeOne, roomJSON(eveRoom, "Eve", focused: "eve"), roomJSON(codexRoom, "Codex", focused: "codex")],
            "preferences": ["completionChime": true, "reduceMotion": false, "backgroundRoom": false, "conversationRounds": 2, "localOpenClawAuthorAliases": [],
                            "autoScrollReplies": true, "startRepliesAtPrompt": true, "grok": ["authorAliases": [], "created": true, "name": "Grok"],
                            "sidebarVisible": true, "textCompletion": true, "automaticCorrection": false, "openFloor": false, "readFirst": true,
                            "chimeIn": true, "returnSends": false, "localOpenClawDisplayName": "Eve"]
        ]
        let root = try NativeTemporaryDirectory.createWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try JSONSerialization.data(withJSONObject: library, options: [.prettyPrinted]).write(to: root.appendingPathComponent("workspace.json"))
        let center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control"), driver: ShotsComputerDriver(), live: false, initialIdle: 3600)
        center.update { $0.enabledAgents["eve"] = true; $0.enabledAgents["claude"] = true }
        let store = ConversationStore(directory: root, transportFactory: { _, _ in ShotsSilentTransport() }, computer: center)
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        RemoteOpenClawCatalog.records = [hedy]
        defer { RemoteOpenClawCatalog.records = [] }
        UnifiedSettingsView.revisionForScreenshots = "c93aaf3"
        // Beta 16 polish: the footer reads the app's own version and build (Info.plist), never a revision.
        UnifiedSettingsView.bundleInfoForScreenshots = ["CFBundleShortVersionString": "2026.12.17", "CFBundleVersion": "16"]

        // Fixture connector reports (test data, never real accounts).
        // A fixed clock (Polish 4): every time below and every drawn "12 min" come from this one
        // date (Sat Nov 21 2026, 21:00 UTC), set on each drawn view with \.silkwireFixedNow. Before,
        // the views read the live clock, so a slow run could draw "13 min".
        let now = Date(timeIntervalSince1970: 1_795_294_800)
        func detail(_ agent: String, model: String, usage: [UsageWindow] = [], permissions: String, status: ConnectorStatus = .confirmed) -> ConnectionDetail {
            ConnectionDetail(agent: agent, installed: true, signedIn: status == .confirmed, account: "Fixture account (test data)", model: model, effort: "", speed: "",
                             permissions: permissions, usage: usage, models: [], checkedAt: now.addingTimeInterval(-300), accountStatus: status)
        }
        /// The fixture reports and seats. Set again before each pass and after the room is drawn,
        /// because a room that connects resets seats (and would start an account check).
        func seed() {
            store.connectionDetails = [
                detail("eve", model: "fixture-gateway-model", permissions: "Gateway permissions, unchanged by Silkwire"),
                detail("claude", model: "fixture-claude-model", permissions: "Trusted Staging: private edits, builds and tests"),
                detail("codex", model: "fixture-codex-model", usage: [UsageWindow(label: "Weekly", remainingPercent: 71, resetsAt: now.addingTimeInterval(3 * 86400).timeIntervalSince1970)], permissions: "Trusted Staging: private edits, builds and tests"),
                detail("grok", model: "helper default, not reported", permissions: "Helper default"),
                detail(hedy.agent, model: "", permissions: "Gateway permissions, unchanged by Silkwire", status: .unavailable)
            ]
            store.connectionsCheckedAt = now.addingTimeInterval(-300)
            // Collaboration: Eve quiet for 12 minutes, Codex replying, Claude and Grok ready, Hedy not connected.
            store.seats["eve"] = Seat(state: "connected", message: "Connected", active: true, activity: "Replying", startedAt: now.addingTimeInterval(-14 * 60), lastEventAt: now.addingTimeInterval(-12 * 60))
            store.seats["claude"] = Seat(state: "connected", message: "Connected")
            store.seats["codex"] = Seat(state: "connected", message: "Connected", active: true, activity: "Replying", startedAt: now.addingTimeInterval(-40), lastEventAt: now.addingTimeInterval(-2))
            store.seats["grok"] = Seat(state: "connected", message: "Connected")
            store.seats[hedy.agent] = Seat()
            store.connectionsLoading = false
        }
        seed()
        store.conversation.messages = [
            Message(author: "Jason", text: "Can each of you check the new Team panel against the three moments?", state: "completed", createdAt: now.addingTimeInterval(-15 * 60)),
            Message(author: "Claude", text: "Done for (b): the default lives in Settings › Teammates, and the list under it shows which rooms follow it.", state: "completed", createdAt: now.addingTimeInterval(-14 * 60)),
            Message(author: "Eve", text: "", state: "streaming", createdAt: now.addingTimeInterval(-14 * 60)),
            Message(author: "Codex", text: "", state: "streaming", createdAt: now.addingTimeInterval(-40))
        ]

        // MARK: Rules on the fixture
        check(store.teammateRooms("eve").map(\.title).sorted() == ["Collaboration", "Eve"], "Eve's rooms: Collaboration and her own one-on-one only (not Claude's or Codex's)")
        check(store.teammateRooms("claude").first { $0.title == "Claude" }?.override.effort == "max", "Claude's one-on-one keeps its saved choice")
        check(store.roomMarker("eve", in: collaboration, now: now) == .quiet(minutes: 12), "Eve, quiet 12 minutes in Collaboration, reads as quiet")
        check(store.roomMarker("codex", in: collaboration, now: now) == .replying, "Codex, with new output, reads as replying")
        check(store.teammateNeedsAttention("eve", now: now) && !store.teammateNeedsAttention("claude", now: now), "Eve needs attention; Claude doesn't")
        check(store.liveRooms(of: "claude").map(\.title) == ["Collaboration"], "Disconnect everywhere names only the rooms where Claude is connected now")
        check(store.teammateNeedsAttention(hedy.agent, now: now), "Hedy, whose account couldn't be checked, needs attention")
        check(store.canStartNewSession("claude", in: collaboration) && !store.canStartNewSession("eve", in: collaboration), "New session: offered for a ready teammate, not for one still replying")

        // MARK: Drawn screens
        let window = NSWindow(contentRect: offscreenRect(width: 1184, height: 2200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        let settingsSize = NSSize(width: 1184, height: 822 - 28), fullSize = NSSize(width: 1184, height: 1448 - 28), roomSize = NSSize(width: 1184, height: 762 - 28)
        func settings(_ teammate: String, size: NSSize, name: String) -> String {
            SettingsNavigation.shared.show(.teammates, teammate: teammate)
            let host = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: size).environment(\.silkwireFixedNow, now))
            host.frame = NSRect(origin: .zero, size: size)
            window.contentView?.addSubview(host); spin(5)
            let text = save(host, name)
            host.removeFromSuperview(); spin(1)
            return text
        }
        func roomShot(_ name: String) -> String {
            let host = NSHostingView(rootView: ConversationView(store: store, notifications: CompletionNotifications()).frame(width: roomSize.width, height: roomSize.height).environment(\.silkwireFixedNow, now))
            host.frame = NSRect(origin: .zero, size: roomSize)
            window.contentView?.addSubview(host); spin(6)
            let text = save(host, name)
            host.removeFromSuperview(); spin(1)
            return text
        }
        func panel(_ agent: String, _ name: String) -> String {
            let view = NSHostingView(rootView: TeamSettingsPanel(store: store, selected: .constant(agent)).silkwireAppearance().environment(\.silkwireFixedNow, now))
            view.frame = NSRect(x: 0, y: 0, width: 721, height: 540)
            window.contentView?.addSubview(view); spin(4)
            let text = save(view, name)
            view.removeFromSuperview(); spin(1)
            return text
        }
        for (mode, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", NSAppearance.Name.aqua)] {
            window.appearance = NSAppearance(named: appearance)
            seed()
            check(store.connectionDetails.count == 5 && store.connectionDetails.allSatisfy { $0.account == "Fixture account (test data)" }, "\(mode): the fixture reports are the ones drawn (no live check replaced them)")
            SilkwireDefaults.store.set(mode == "dark" ? ThemeChoice.midnight.rawValue : ThemeChoice.parchment.rawValue, forKey: ThemeChoice.storageKey)

            let overview = settings("all", size: settingsSize, name: "overview-\(mode)")
            check(has(overview, "Teammates") && has(overview, "Check all again") && has(overview, "Add a teammate") && has(overview, "Needs attention 2"), "\(mode) overview: title, actions and the attention filter (Eve quiet, Hedy's account unchecked)")
            check(has(overview, "Anthropic") && has(overview, "Codex CLI") && has(overview, "Gateway on this Mac"), "\(mode) overview: grouped by provider")
            check(has(overview, "No new output in Collaboration") && has(overview, "Replying in Collaboration"), "\(mode) overview: room summaries fit and are in plain words")
            check(has(overview, "Last reply") && !has(overview, "Provider default") && !has(overview, "not wired yet"), "\(mode) overview: the Last reply column, with no unwired tag")
            check(has(overview, "Silkwire Staging · Version 2026.12.17 (16)"), "\(mode) overview: the sidebar footer shows the app's version and build")
            check(!has(overview, "Grok · xAI") && !has(overview, "Save Grok name"), "\(mode) overview: no Grok-only setup block")

            for (agent, label) in [("eve", "eve"), ("claude", "claude"), ("grok", "grok"), (hedy.agent, "hedy")] {
                let page = settings(agent, size: fullSize, name: "\(label)-full-\(mode)")
                check(has(page, "Account") && has(page, "Default model") && has(page, "Usage") && has(page, "About this connection") && has(page, "Connection history"), "\(mode) \(label): sections in order are drawn")
                check(!page.contains(normalized("this room")), "\(mode) \(label): Settings never says 'this room'")
                if label == "claude" { check(has(page, "Own choice: Max") && has(page, "Sent on the next message") && !has(page, "not wired yet"), "\(mode) claude: the room's own effort, sent on the next message") }
                if label == "eve" { check(has(page, "Disconnect everywhere") && has(page, "Eve may control this Mac") && has(page, "Set in Eve's gateway") && !has(page, "not wired yet"), "\(mode) eve: disconnect, computer control, and the gateway note") }
                if label == "grok" { check(has(page, "Model list not reported") && has(page, "Sent on the next message") && !has(page, "Grok Build default (not reported)"), "\(mode) grok: effort can be sent; the model list is not invented") }
                if label == "hedy" { check(has(page, "Couldn't check") && !has(page, "may control this Mac"), "\(mode) hedy: one account status; no computer-control switch for a remote teammate") }
            }
            _ = settings("eve", size: settingsSize, name: "eve-window-\(mode)")
            TeammatePage.confirmingForScreenshots = "codex"
            let codex = settings("codex", size: NSSize(width: 1184, height: 1440 - 28), name: "codex-confirm-\(mode)")
            TeammatePage.confirmingForScreenshots = nil
            check(has(codex, "Disconnect Codex everywhere?") && has(codex, "Collaboration") && has(codex, "Conversations are kept"), "\(mode) codex: the confirm names the room and keeps conversations")

            _ = roomShot("room-\(mode)")
            seed()
            // The room's message list is lazy and doesn't draw offscreen, so the card and the header
            // strip are drawn on their own (the same views the room uses).
            let card = NSHostingView(rootView: VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 9) { InitialCircle(name: "Eve", size: 26); Text("Eve").font(.system(size: 15, weight: .semibold)) }
                    StalledReplyNote(seat: store.seats["eve"]!, actions: StalledReplyActions(name: "Eve", accountSignedIn: true, stop: {}, openTeam: {}))
                }.silkwireCard(SilkwireTheme.agentBubble).frame(width: 720).padding(20).silkwireAppearance().environment(\.silkwireFixedNow, now))
            card.frame = NSRect(x: 0, y: 0, width: 760, height: 260)
            window.contentView?.addSubview(card); spin(4)
            let cardText = save(card, "stalled-card-\(mode)")
            card.removeFromSuperview()
            check(has(cardText, "No new output in this room for 12 min") && has(cardText, "Eve's account is signed in") && has(cardText, "Stop reply in this room") && has(cardText, "More in Team panel"), "\(mode) room: Eve's card shows the stuck reply and this room's actions")
            let eve = panel("eve", "panel-eve-\(mode)")
            check(has(eve, "Team in Collaboration") && has(eve, "This room only") && has(eve, "No new output for 12 min") && has(eve, "Stop reply in this room") && !has(eve, "Retry in this room"), "\(mode) panel eve: stuck reply offers Stop only")
            check(has(eve, "Set in Eve's gateway") && has(eve, "For the next reply") && !has(eve, "not wired yet"), "\(mode) panel eve: the gateway sets model, effort and speed, and the panel says what's in effect")
            let claude = panel("claude", "panel-claude-\(mode)")
            check(has(claude, "New session in this room") && has(claude, "Disconnect in this room"), "\(mode) panel claude: New session in this room, with Disconnect beside it")
            store.setRoomOverride("fast", .speed, for: "claude", in: collaboration)
            let override = panel("claude", "panel-claude-override-\(mode)")
            check(has(override, "This room: Fast") && has(override, "Reset to default") && has(override, "Fast uses your plan faster"), "\(mode) panel claude: a room's Fast choice is this room's, with Reset")
            store.useAppDefault(nil, for: "claude", in: collaboration)
            let hedyPanel = panel(hedy.agent, "panel-hedy-\(mode)")
            check(has(hedyPanel, "Open Hedy's account in Settings") && has(hedyPanel, "affects every room"), "\(mode) panel hedy: an account problem points to Settings")
            let grok = panel("grok", "panel-grok-\(mode)")
            check(has(grok, "Model list not reported") && has(grok, "For the next reply") && !has(grok, "Grok Build default (not reported)"), "\(mode) panel grok: effort is offered; no model is invented")
        }

        // MARK: Twenty teammates (GOAL 02 and 13), dark
        let extra = (6...20).map { RemoteOpenClawConnection(name: "Teammate \($0)", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://t\($0).synthetic.invalid/") }
        RemoteOpenClawCatalog.records = [hedy] + extra
        store.conversation.roomMembers = team + extra.map(\.agent)
        store.conversation.remoteParticipants = [hedy.agent] + extra.map(\.agent)
        for record in extra { store.seats[record.agent] = Seat(state: "connected", message: "Connected") }
        window.appearance = NSAppearance(named: .darkAqua)
        SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        let twenty = settings("all", size: NSSize(width: 1184, height: 2130 - 28), name: "overview-20-dark")
        check(has(twenty, "Find a teammate") && has(twenty, "All 20"), "20 teammates: the overview offers Find a teammate")
        // The room header's teammate circles were removed (Jason, Nov 21); nothing to draw here.
        let panelTwenty = panel("eve", "panel-20-dark")
        check(has(panelTwenty, "Find in this room"), "20 teammates: the Team panel offers Find in this room")

        // Eve's review: Tab from "Find in this room" moves real keyboard focus. Real key events,
        // with the real composer (holding a draft) behind the panel in the same window.
        final class KeyBox { var selected = "eve"; var closed = 0 }
        let keys = KeyBox()
        let keyWindow = NSWindow(contentRect: offscreenRect(width: 900, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        keyWindow.isReleasedWhenClosed = false
        let composer = AttachmentTextView(frame: NSRect(x: 0, y: 580, width: 300, height: 40))
        composer.string = "Draft behind the panel"
        keyWindow.contentView?.addSubview(composer)
        let keyPanel = NSHostingView(rootView: TeamSettingsPanel(store: store, selected: Binding(get: { keys.selected }, set: { keys.selected = $0 }), close: { keys.closed += 1 }))
        keyPanel.frame = NSRect(x: 0, y: 0, width: 760, height: 560)
        keyWindow.contentView?.addSubview(keyPanel)
        keyWindow.makeKeyAndOrderFront(nil)   // never activated: focus is never taken from Jason
        keyWindow.makeFirstResponder(composer); spin(4)
        func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: keyWindow.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { return }
            NSApp.postEvent(event, atStart: false)
            while let next = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.1), inMode: .default, dequeue: true) { NSApp.sendEvent(next) }
            spin(1)
        }
        func findField(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == "Find in this room" { return field }
            for child in view.subviews { if let found = findField(child) { return found } }
            return nil
        }
        let draftBefore = store.conversation.draft
        if let search = findField(keyPanel) {
            keyWindow.makeFirstResponder(search); spin(2)
            // Eve, round 2: Find matches nobody, then Tab and Return do nothing at all.
            let selectedBefore = keys.selected
            store.connectionsPresented = false
            press(6, "z"); press(6, "z"); press(6, "z")
            check(search.stringValue == "zzz", "typing a search that matches nobody")
            press(48, "\t"); press(36, "\r")
            check(!store.connectionsPresented && keys.closed == 0 && store.seats["eve"]?.active == true && keys.selected == selectedBefore,
                  "no matches: Tab then Return acts on nobody (not the teammate selected earlier)")
            check(composer.string == "Draft behind the panel" && store.conversation.draft == draftBefore, "no matches: the draft behind the panel is unchanged")
            keyWindow.makeFirstResponder(search); spin(2)
            press(51, "\u{7f}"); press(51, "\u{7f}"); press(51, "\u{7f}")
            check(search.stringValue.isEmpty, "the search is cleared again")
            press(4, "h"); press(14, "e"); press(2, "d")
            check(search.stringValue == "hed" && composer.string == "Draft behind the panel", "typing in Find in this room reaches the search field, not the draft")
            press(48, "\t")
            check(!(keyWindow.firstResponder is NSTextView && (keyWindow.firstResponder as? NSTextView)?.isFieldEditor == true), "Tab moves real keyboard focus out of the search field")
            check(keys.selected == hedy.agent, "the ring starts on the first teammate the search shows (Hedy)")
            press(48, "\t")
            press(7, "x")
            check(search.stringValue == "hed", "after Tab, the search field gets nothing more")
            let eveActive = store.seats["eve"]?.active == true
            store.connectionsPresented = false
            press(36, "\r")
            check(store.connectionsPresented && SettingsNavigation.shared.teammate == hedy.agent && keys.closed == 1, "Return fires only the highlighted action: Open Hedy's account in Settings")
            check((store.seats["eve"]?.active == true) == eveActive && keys.selected == hedy.agent, "no other action fired (Eve's reply wasn't stopped; selection unchanged)")
            check(composer.string == "Draft behind the panel" && store.conversation.draft == draftBefore, "the draft behind the panel is unchanged")
            store.connectionsPresented = false
        } else { check(false, "the 20-teammate panel shows Find in this room") }
        keyPanel.removeFromSuperview(); keyWindow.close(); spin(1)

        window.close()
        SilkwireDefaults.store.removeObject(forKey: ThemeChoice.storageKey)
        UnifiedSettingsView.revisionForScreenshots = nil
        UnifiedSettingsView.bundleInfoForScreenshots = nil
        SettingsNavigation.shared.show(.general, teammate: "all")
        if keep != nil { print("Screenshots: " + shots.path) }
        print("SettingsRedesign4ShotsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
