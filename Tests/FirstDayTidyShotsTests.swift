import AppKit
import Foundation
import SwiftUI
import Vision

// First-day tidy (phase 2 of Jason's clean-VM walkthrough, Nov 26): a brand-new user, "John
// Doe", who renamed Claude "Steve" and Codex "Producer", never sees a name, page or wording
// inherited from Jason's own setup. Drawn offscreen (run with --offscreen) in light and dark
// on a fresh synthetic library, read back with on-device OCR:
//   sidebar + one-on-one · the team room (with messages from before the renames) · the
//   Workbench edit sheet · Future · Alexandria home · Team memory.
// The briefing text each fake teammate receives is checked the same way. The user and both
// teammates are renamed, the library is reopened, and the older room's messages must still
// belong to the right authors. Nothing leaves the Mac: fake teammates, no providers.
// SILKWIRE_FIRST_DAY_SHOTS=<folder> keeps the PNGs, ocr.txt and prompts.txt.

@MainActor enum Mac {
    static var signedIn: Set<String> = []
    static var sent: [(agent: String, text: String)] = []
}

@MainActor final class FakeTeammate: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        guard Mac.signedIn.contains(agent) else { throw nativeFailure("Not signed in on this synthetic Mac.") }
        let value = saved ?? ProviderIdentity(id: "synthetic-\(agent)-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Mac.sent.append((agent, text))
        let reply = agent == "claude" ? "Hi John! A reading list is a good first project: small, useful and easy to finish." : "Agreed. I can sketch the screens once the list format is settled."
        eventHandler?(.delta(reply)); eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {
        let on = Mac.signedIn.contains(agent)
        return ConnectionDetail(agent: agent, installed: true, signedIn: on, account: on ? "synthetic account" : "Not signed in", model: "Provider default", effort: "Provider default",
                                speed: "Provider default", permissions: "Not checked", usage: [], models: [], note: nil, accountStatus: on ? .confirmed : .signedOut)
    }
}

private final class ShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct FirstDayTidyShotsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required (run with --offscreen)") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default
        let environment = ProcessInfo.processInfo.environment
        let shots = environment["SILKWIRE_FIRST_DAY_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("first-day-shots-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("FirstDayTidyShots-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root); AgentBriefing.folderOverride = nil; UserIdentity.invalidate() }

        // A fresh library: John set up Claude and Codex, had one team conversation, and only
        // then renamed himself and both teammates.
        var project = Project(); project.name = "My first project"; project.participants = ["claude", "codex"]; project.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Team room"; team.roomMembers = ["claude", "codex"]
        let day = Date(timeIntervalSinceNow: -86_400)
        team.messages = [
            Message(author: ReplyScroll.userAuthor, text: "What should we build first?", state: "sent", requestId: "r1", createdAt: day),
            Message(author: "Claude", text: "A reading list: small, useful and finishable in a weekend.", state: "completed", requestId: "r1", createdAt: day.addingTimeInterval(30)),
            Message(author: "Codex", text: "Agreed. I can set up the project folder when you're ready.", state: "completed", requestId: "r1", createdAt: day.addingTimeInterval(60))
        ]
        var solo = Conversation(); solo.projectID = project.id; solo.title = "Claude · one on one"; solo.focusedAgent = "claude"; solo.recipient = "claude"; solo.roomMembers = ["claude"]
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true
        var workspace = ConversationWorkspace(activeID: solo.id, conversations: [solo, team], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true); try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder) // already answered the Beta name notice
        // John chose "Let my teammates use this name", so his briefings carry it (fix 2: with
        // sharing off they read "the user"; NameSharingOffTests covers that).
        var profile = UserProfile(); profile.preferredName = "John"; profile.shareIntroduction = true
        try AgentBriefing.save(profile)
        let env = WorkspaceEnvironment(staging: true, library: root)
        func open() -> ConversationStore { ConversationStore(directory: root, transportFactory: { agent, _ in FakeTeammate(agent) }, environment: env, workspaceSandbox: env, sqlite: false) }

        // Rename the user and both teammates, then reopen the library.
        do {
            let first = open()
            check(first.storageError == nil, "the fresh synthetic library opens")
            profile.preferredName = "John Doe"; try AgentBriefing.save(profile)
            check(first.renameTeammate("claude", to: "Steve") && first.renameTeammate("codex", to: "Producer"), "John renames Claude 'Steve' and Codex 'Producer'")
            first.shutdown()
        }
        UserIdentity.invalidate()
        Mac.signedIn = ["claude"]
        let store = open()
        defer { store.shutdown() }
        check(names["claude"] == "Steve" && names["codex"] == "Producer" && UserIdentity.display == "John Doe", "after reopening: Steve, Producer and John Doe")
        check(store.conversations.first { $0.id == solo.id }?.title == "Steve · one on one", "the one-on-one Silkwire titled after Claude now reads 'Steve · one on one'")
        let persisted = try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: root.appendingPathComponent("workspace.json")))
        let savedMessages = persisted.conversations.first { $0.id == team.id }?.messages ?? []
        check(savedMessages.map(\.text) == team.messages.map(\.text) && savedMessages.map(\.author) == team.messages.map(\.author), "older room: every saved message and author matches before rendering")
        store.connect()

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is ShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func wait(_ label: String, _ seconds: Double = 20, _ condition: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if condition() { return true }; pump(0.1) }
            print("    timed out: \(label)"); return condition()
        }

        // MARK: Workbench card (the edit sheet) and today's state for Alexandria
        let board = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project.id)
        _ = try board.update { board in
            var item = FeatureItem(id: "F000001", title: "Reading list app", description: "What to build: a list of books with a 'read' checkbox.",
                                   acceptanceCriteria: ["Adding a book keeps it after a restart"], status: .proposed, owner: "claude", priority: .normal, originRoomID: team.id)
            item.sendTo = "claude"; item.jasonDecision = "Start with the reading list."
            var blank = item; blank.description = ""; blank.jasonDecision = ""
            board.record(blank, replacing: nil, actor: ReplyScroll.userAuthor, roomID: team.id, reason: "Created the card", at: day)
            board.record(item, replacing: blank, actor: "claude", roomID: team.id, reason: "Wrote the brief", at: day.addingTimeInterval(120))
            board.nextID = 2
        }
        let presenter = WorkbenchPresenter.shared
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("app.silkwire.tests.first-day." + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        presenter.pasteboard = pasteboard
        presenter.refresh(store)

        // Briefing text, checked like the screens.
        let inherited = try NSRegularExpression(pattern: #"\b(Jason|Eve|Hedy)\b"#)
        // "Claude Code" (the tool), the default brief's one provider line, and the sidebar
        // plan meter ("Claude Not reported") are allowed. The meter names the provider.
        // A renamed seat still must not be labeled Claude or Codex.
        let seatNames = try NSRegularExpression(pattern: #"\bClaude\b(?! Code|, Codex and OpenClaw are supported providers|\s+Not reported)|(?<!Claude, )\bCodex\b(?! and OpenClaw are supported providers|\s+Not reported)"#)
        func hits(_ regex: NSRegularExpression, _ text: String) -> [String] {
            regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                Range(match.range, in: text).map { range in
                    let lower = text.index(range.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
                    let upper = text.index(range.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
                    return text[lower..<upper].replacingOccurrences(of: "\n", with: " ")
                }
            }
        }
        // MARK: Pictures
        struct Line { let text: String; let box: CGRect }
        func capture(_ host: NSView, _ name: String) throws -> [Line] {
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return [] }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name + ".png"))
            guard let image = bitmap.cgImage else { return [] }
            let scale = CGFloat(image.width) / host.bounds.width, tile = 2400, overlap = 1200
            var found: [Line] = []
            var y = 0
            while y < image.height {
                var x = 0
                while x < image.width {
                    let rect = CGRect(x: x, y: y, width: min(tile, image.width - x), height: min(tile, image.height - y))
                    if let piece = image.cropping(to: rect) {
                        let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
                        try? VNImageRequestHandler(cgImage: piece).perform([request])
                        for result in request.results ?? [] {
                            guard let text = result.topCandidates(1).first?.string else { continue }
                            let b = result.boundingBox
                            let box = CGRect(x: (rect.minX + b.minX * rect.width) / scale, y: (rect.minY + (1 - b.maxY) * rect.height) / scale, width: b.width * rect.width / scale, height: b.height * rect.height / scale)
                            if !found.contains(where: { $0.text == text && abs($0.box.minX - box.minX) < 8 && abs($0.box.minY - box.minY) < 8 }) { found.append(Line(text: text, box: box)) }
                        }
                    }
                    x += tile - overlap
                }
                y += tile - overlap
            }
            return found.sorted { $0.box.minY == $1.box.minY ? $0.box.minX < $1.box.minX : $0.box.minY < $1.box.minY }
        }
        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", "silo.width", "alexandria.readerWidth", "alexandria.placement", "alexandria.drafts", WorkbenchLayout.widthKey, ThemeChoice.storageKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
        defaults.removeObject(forKey: "alexandria.readerWidth"); defaults.removeObject(forKey: "alexandria.placement"); defaults.removeObject(forKey: "alexandria.drafts")
        AgentTestWorkbench.recording = true

        var ocr: [String] = []
        let allowed = ["Claude Code", "Jason Armstrong"]
        func shoot(_ screen: String, dark: Bool) throws {
            let mode = dark ? "dark" : "light"
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defaults.set((dark ? ThemeChoice.midnight : .parchment).rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            let roomID = screen == "sidebar-one-on-one" ? solo.id : team.id
            if store.conversation.id != roomID { _ = store.selectConversation(roomID) }
            _ = wait("room connected for the picture", 10) { !store.connecting }
            defaults.set(SiloNavigator.encode(.init(openIDs: [roomID], focusedID: roomID)), forKey: "silo.deck.v1")
            switch screen {
            case "workbench-edit":
                AlexandriaState.initialDrawer = .workbench
                presenter.refresh(store)
                if let current = presenter.board, let item = current.items.first(where: { $0.id == "F000001" }) {
                    presenter.editing = FeatureEditorSnapshot(projectID: project.id, roomID: team.id, revision: current.revision, item: item)
                }
            case "future": AlexandriaState.initialDrawer = .future
            case "alexandria-home", "team-memory": AlexandriaState.initialDrawer = .alexandria
            default: AlexandriaState.initialDrawer = nil
            }
            let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, dark ? .dark : .light)))
            host.appearance = appearance
            // The edit sheet is tall: a taller window shows the decision field and its label.
            host.frame = NSRect(x: 0, y: 0, width: 1440, height: screen == "workbench-edit" ? 1300 : 900)
            let window = ShotWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = appearance
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }
            guard !NSApplication.shared.isActive, window.frame.maxX < 0 || window.frame.maxY < 0 else { throw nativeFailure("Shots window must stay off screen") }
            if screen == "alexandria-home" { AgentTestWorkbench.library?.go(.home) }
            if screen == "team-memory" { AgentTestWorkbench.library?.go(.teamMemory) }
            for _ in 0..<5 { host.layoutSubtreeIfNeeded(); pump(0.3) }
            let name = "\(screen)-\(mode)"
            let lines = try capture(host, name)
            var text = lines.map(\.text).joined(separator: "\n")
            ocr.append("=== \(name)\n" + text)
            for phrase in allowed { text = text.replacingOccurrences(of: phrase, with: "") }
            let people = hits(inherited, text), seats = hits(seatNames, text)
            check(people.isEmpty, "\(name): no Jason, Eve or Hedy on screen" + (people.isEmpty ? "" : " — \(people.prefix(3))"))
            check(seats.isEmpty, "\(name): 'Claude'/'Codex' never shown as a seat name" + (seats.isEmpty ? "" : " — \(seats.prefix(3))"))
            check(!text.contains("Your teammate"), "\(name): no 'Your teammate' placeholder")
            let joined = lines.map(\.text).joined(separator: " ")
            switch screen {
            case "sidebar-one-on-one":
                check(joined.contains("Steve"), "\(name): Steve is named in the sidebar and the room")
                check(joined.contains("John Doe") || joined.contains("John"), "\(name): John's own messages and footer carry his name")
            case "older-room-reopened":
                check(joined.contains("Steve") && joined.contains("Producer") && joined.contains("John Doe"), "\(name): the older messages show John Doe, Steve and Producer")
                // Both panes can be visible. Keyboard focus can move to the solo
                // composer during layout without replacing the team transcript.
                let displayed = store.savedConversation(roomID)?.messages ?? []
                check(roomID == team.id && displayed.map(\.text) == team.messages.map(\.text) && displayed.map(\.author) == team.messages.map(\.author), "\(name): exact reopened transcript and authors")
                // Vision sometimes reads the f in folder as t in Parchment. Check the
                // surrounding sentence and all three bubbles, with the exact text above.
                let folderLine = joined.range(of: #"I can set up the project [ft]older when you['’]re ready"#, options: .regularExpression) != nil
                check(joined.contains("What should we build first") && joined.contains("A reading list: small, useful") && folderLine, "\(name): the older room's messages are all there")
            case "team-room":
                check(joined.contains("Steve") && joined.contains("Producer"), "\(name): the older messages show Steve and Producer")
            case "workbench-edit":
                check(joined.contains("John Doe’s decision") || joined.contains("John Doe's decision"), "\(name): the decision field is John Doe's")
            case "alexandria-home":
                check(joined.contains("Steve") && joined.contains("Producer") && joined.contains("Homes organize pages"), "\(name): homes for Steve and Producer; the new footer")
                check(!joined.uppercased().contains("OUTSIDE REVIEWS"), "\(name): Outside Reviews stay hidden until a report exists")
                check(joined.contains("Import…") || joined.contains("Import..."), "\(name): Obsidian import sits under Import…")
            case "team-memory":
                check(joined.contains("Teammate briefings"), "\(name): Silkwire's briefing pages sit under the Teammate briefings fold-out")
                check(joined.range(of: "Filter [0O] notes", options: .regularExpression) != nil, "\(name): the filter counts only real saved notes (0 for a new user)")
                check(joined.contains(Alexandria.teamMemoryEmpty) || joined.contains("will appear here"), "\(name): one friendly empty-state line")
            default: break
            }
            presenter.editing = nil
            window.orderOut(nil); window.contentView = nil; window.close()
            pump(0.2)
        }
        // The older room, reopened after the renames, before anything new is sent.
        for dark in [true, false] { try shoot("older-room-reopened", dark: dark) }

        // MARK: Conversations (the briefing each fake teammate receives is kept)
        func sendAndWait(_ text: String, replies: Int, _ label: String) -> [(agent: String, text: String)] {
            let before = Mac.sent.count
            let done = store.conversation.messages.filter { $0.state == "completed" }.count
            store.conversation.draft = text; store.send()
            _ = wait(label) { !store.busy && store.conversation.messages.filter { $0.state == "completed" }.count >= done + replies }
            return Array(Mac.sent.dropFirst(before))
        }
        _ = store.selectConversation(solo.id)
        check(wait("Steve connects in the one-on-one") { !store.connecting && store.seats["claude"]?.state == "connected" }, "Steve connects in the one-on-one")
        let solos = sendAndWait("Hi Steve, what's a good first project?", replies: 1, "Steve replies")
        check(solos.count == 1 && solos.first?.agent == "claude", "the one-on-one message reaches only Steve")
        var prompts: [String] = []
        func record(_ label: String, _ sent: [(agent: String, text: String)]) { for item in sent { prompts.append("=== \(label) → \(item.agent)\n\(item.text)") } }
        record("one-on-one", solos)

        _ = store.selectConversation(team.id)
        check(wait("team room connects", 20) { !store.connecting && store.seats["claude"]?.state == "connected" }, "the team room connects Steve (Producer isn't signed in yet)")
        let alone = sendAndWait("Steve and Producer: a quick hello?", replies: 1, "Steve replies alone")
        record("team room, Producer not connected", alone)
        Mac.signedIn.insert("codex")
        store.connect()
        check(wait("Producer connects", 20) { !store.connecting && store.seats["codex"]?.state == "connected" && store.seats["claude"]?.state == "connected" }, "Producer connects once signed in")
        let together = sendAndWait("Thanks, both. One idea each for the list?", replies: 2, "both reply")
        record("team room, both connected", together)
        try prompts.joined(separator: "\n\n").appending("\n").write(to: shots.appendingPathComponent("prompts.txt"), atomically: true, encoding: .utf8)

        for item in solos + alone + together {
            let found = hits(inherited, item.text)
            check(found.isEmpty, "briefing to \(names[item.agent] ?? item.agent): no Jason, Eve or Hedy" + (found.isEmpty ? "" : " — \(found.prefix(3))"))
            let seats = hits(seatNames, item.text)
            check(seats.isEmpty, "briefing to \(names[item.agent] ?? item.agent): 'Claude'/'Codex' never used as a seat name" + (seats.isEmpty ? "" : " — \(seats.prefix(3))"))
            check(item.text.contains("CURRENT REQUEST FROM JOHN DOE:"), "briefing to \(names[item.agent] ?? item.agent): the request is John Doe's")
        }
        if let one = solos.first?.text {
            check(one.contains(NativeRoom.addressedOnlyToYou), "one-on-one briefing: 'This message is addressed only to you.'")
            check(!one.contains("Teammates invited") && !one.contains("Producer") && !one.contains("ASK_TEAMMATE"), "one-on-one briefing: no other seats, no hand-off instructions")
            check(!one.contains("teammates' replies to this current request"), "one-on-one briefing: no team-room rules")
        }
        if let lone = alone.first(where: { $0.agent == "claude" })?.text {
            check(lone.contains(NativeRoom.nobodyElseConnected), "team briefing while Producer is away: 'Nobody else is connected yet.'")
        } else { check(false, "team briefing while Producer is away was sent") }
        for item in together {
            check(!item.text.contains(NativeRoom.nobodyElseConnected), "team briefing to \(names[item.agent] ?? item.agent) once both are here: no 'Nobody else is connected yet.'")
            check(item.text.contains("Steve (claude)") && item.text.contains("Producer (codex)"), "team briefing to \(names[item.agent] ?? item.agent): the roster says Steve and Producer")
        }

        // Older messages keep their authors after the renames and the reopen.
        let room = store.conversations.first { $0.id == team.id }
        let older = room?.messages.prefix(3).map { TeammateAuthors.seat(for: $0.author) } ?? []
        check(older == ["user", "claude", "codex"], "the older room's messages still belong to John, Steve and Producer")
        check(RoomFollowUps.agent(named: "Claude") == "claude" && RoomFollowUps.agent(named: "Steve") == "claude", "hand-offs and follow-ups find Steve by either name")
        check(TeammateTags.matches(in: "@Steve, @Producer: thoughts?", names: names).map(\.seat) == ["claude", "codex"], "@Steve and @Producer reach their seats")

        for dark in [true, false] {
            for screen in ["sidebar-one-on-one", "team-room", "workbench-edit", "future", "alexandria-home", "team-memory"] { try shoot(screen, dark: dark) }
        }
        // MARK: Item 4: setup never locks out a Grok that's already connected
        Mac.signedIn.insert("grok")
        check(store.createGrokTeammate(name: "Ace"), "Grok is created in Teammates (named Ace)")
        store.refreshConnections()
        check(wait("Grok's account check", 20) { !store.connectionsLoading && store.accountMarker("grok") == .signedIn }, "Grok reads as connected")
        let driver = OnboardingTestDriver()
        OnboardingView.testDriver = driver
        defer { OnboardingView.testDriver = nil }
        let setupWindow = ShotWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        setupWindow.isReleasedWhenClosed = false
        let setupHost = NSHostingView(rootView: OnboardingView(store: store, setup: SetupModel.shared))
        setupHost.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        setupWindow.contentView = setupHost
        setupWindow.orderFront(nil)
        pump(1.5)
        if let read = driver.read {
            for _ in 0..<6 where read().step != .team { driver.primary?(); if read().step == .name { driver.setName?("John Doe") }; pump(0.4) }
            check(read().step == .team, "setup reaches the team step")
            let grokBadge = TeammatePickerRules.badge(.grok, read().states[.grok] ?? .notFound)
            check(grokBadge.text == "Ready" && grokBadge.ready, "item 4: a connected Grok's card reads Ready (not 'Setup isn't available')")
            if !read().picks.contains(.grok) { driver.toggle?(.grok) }
            pump(0.4)
            check(read().picks.contains(.grok) && read().states[.grok]?.readySeats.map(\.name) == ["Ace"], "item 4: a connected Grok can be picked and counts as ready")
            for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                setupWindow.appearance = NSAppearance(named: appearance); pump(0.6)
                let lines = try capture(setupHost, "setup-team-grok-connected-" + suffix)
                let joined = lines.map(\.text).joined(separator: " ")
                ocr.append("=== setup-team-grok-connected-\(suffix)\n" + lines.map(\.text).joined(separator: "\n"))
                check(joined.contains("Grok") && !joined.contains("available in the app"), "item 4 \(suffix): the team step shows Grok as Ready, not unavailable")
                check(joined.contains("Steve") && joined.contains("Producer") && joined.contains("Ace"), "item 1 \(suffix): setup's picture names the seats as John named them")
            }
        } else { check(false, "the setup window registered its test driver") }
        setupWindow.orderOut(nil); setupWindow.contentView = nil; setupWindow.close()

        AlexandriaState.initialDrawer = nil
        NSApplication.shared.appearance = nil
        try ocr.joined(separator: "\n\n").appending("\n").write(to: shots.appendingPathComponent("ocr.txt"), atomically: true, encoding: .utf8)
        print("FirstDayTidyShotsTests: \(checks) checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
