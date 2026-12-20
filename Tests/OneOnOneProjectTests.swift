import AppKit
import SwiftUI
import Vision

// Beta 16 part B, fix 1 (Codex's review blocker): a teammate's one-on-one stays in its own
// Project. Two disposable Projects, Alpha and Bravo, both with Trace (Claude, renamed) and Codex.
// The real window (ConversationView) is drawn offscreen with a synthetic library and scripted
// teammates; every click is a real mouse event posted at a place read off the picture (OCR), under
// Bravo's card. No provider is contacted, nothing leaves the machine, no real library is opened.
// 1. Alpha has an open one-on-one with Trace, Bravo none: a click under Bravo makes Bravo's own room.
// 2. Clicking again reopens Bravo's room: no second room.
// 3. Alpha open, Bravo archived: a click under Bravo brings back Bravo's original room.
// 4. Alpha archived only, Bravo none: a click under Bravo makes Bravo's room; Alpha's stays as it was.
// 5. The offer before the click (the row's help, and what the click will do) is for Bravo only:
//    with an archived chat only in Alpha, nothing under Bravo offers to bring it back. Offer and
//    click always agree.
// 6. Separate histories and drafts, the right Project on every room, nothing sent.

@MainActor private final class ProjectScopeTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var sends: [String] = []
    let key: String
    init(agent: String, room: String) { key = room + "/" + agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-" + key)
        identity = value
        return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.sends.append(key + ": " + text)
        eventHandler?(.delta("Synthetic reply."))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check") }
}

private final class ProjectScopeWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// The sidebar's words and their boxes (points, top-left origin).
private struct SidebarWords {
    let words: [(String, CGRect)]
    let png: Data?
    init(_ view: NSView, width: CGFloat) throws {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw nativeFailure("No picture") }
        view.cacheDisplay(in: view.bounds, to: rep)
        let factor = CGFloat(rep.pixelsWide) / max(view.bounds.width, 1)
        guard let cg = rep.cgImage, let part = cg.cropping(to: CGRect(x: 0, y: 0, width: width * factor, height: CGFloat(cg.height))) else { throw nativeFailure("No image") }
        png = NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:])
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision2
        request.recognitionLevel = .accurate
        request.usesCPUOnly = true
        try VNImageRequestHandler(cgImage: part).perform([request])
        let w = CGFloat(part.width) / factor, h = CGFloat(part.height) / factor
        words = (request.results ?? []).compactMap { result in
            guard let text = result.topCandidates(1).first?.string else { return nil }
            let box = result.boundingBox
            return (text, CGRect(x: box.minX * w, y: (1 - box.maxY) * h, width: box.width * w, height: box.height * h))
        }
    }
    func boxes(_ text: String) -> [CGRect] {
        words.filter { $0.0.trimmingCharacters(in: .whitespaces).compare(text, options: [.caseInsensitive]) == .orderedSame }.map(\.1).sorted { $0.minY < $1.minY }
    }
    /// `text` in the card headed `card`: the first one below the card's Project row.
    func box(_ text: String, inCard card: String) -> CGRect? {
        guard let header = boxes(card).first else { return nil }
        return boxes(text).first { $0.minY > header.maxY }
    }
    var lines: String { words.map(\.0).joined(separator: " | ") }
}

@main struct OneOnOneProjectTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ name: String) {
            checks += 1
            if ok { print("PASS " + name) } else { failures += 1; print("FAIL: " + name) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApp.setActivationPolicy(.prohibited)
        let files = FileManager.default
        guard let configuredTemp = ProcessInfo.processInfo.environment["TMPDIR"] else { throw nativeFailure("Run through Scripts/test.swift") }
        let temp = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: configuredTemp))
        guard temp.path.hasPrefix("/private/tmp/") || temp.path.hasPrefix("/private/var/folders/") else { throw nativeFailure("Synthetic temp folder only") }
        let root = temp.appendingPathComponent("OneOnOneProject-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_BETA16_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }
        func keep(_ data: Data?, _ name: String) { if let shots, let data { try? data.write(to: shots.appendingPathComponent(name + ".png")) } }

        // MARK: Fixture. Alpha: its team room, Trace's open one-on-one (history and a draft), and
        // Codex's archived one-on-one (history). Bravo: its team room, open, and no one-on-ones.
        func project(_ name: String) -> Project {
            var project = Project()
            project.name = name; project.participants = ["claude", "codex"]; project.autoPlaceholder = false; project.expanded = true
            return project
        }
        let alpha = project("Alpha"), bravo = project("Bravo")
        func room(_ title: String, in project: Project, agent: String? = nil, history: String, age: Double) -> Conversation {
            var room = Conversation()
            room.title = title; room.projectID = project.id
            room.focusedAgent = agent; room.recipient = agent ?? "team"
            room.roomMembers = agent.map { [$0] } ?? project.participants
            room.messages = [Message(author: "Jason", text: history, state: "sent", createdAt: Date(timeIntervalSinceNow: -age - 60)),
                             Message(author: agent == "codex" ? "Codex" : "Claude", text: "Got it.", state: "completed", createdAt: Date(timeIntervalSinceNow: -age))]
            room.updatedAt = Date(timeIntervalSinceNow: -age)
            return room
        }
        let alphaRoom = room("Alpha room", in: alpha, history: "Alpha team notes.", age: 900)
        var alphaTrace = room("Claude · one on one", in: alpha, agent: "claude", history: "Alpha history with Trace.", age: 600)
        alphaTrace.draft = "Alpha draft for Trace"
        var alphaCodex = room("Codex · one on one", in: alpha, agent: "codex", history: "Alpha history with Codex.", age: 1200)
        alphaCodex.archived = true
        let bravoRoom = room("Bravo room", in: bravo, history: "Bravo team notes.", age: 60)
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = true; preferences.completionChime = false
        preferences.grok.created = false
        var workspace = ConversationWorkspace(activeID: bravoRoom.id, conversations: [bravoRoom, alphaRoom, alphaTrace, alphaCodex], projects: [alpha, bravo], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, room in ProjectScopeTransport(agent: agent, room: room) },
                                      environment: environment, workspaceSandbox: environment, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("Synthetic library failed to load") }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You"); try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        SetupModel.folderOverride = root.appendingPathComponent("Setup")
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()
        try SetupModel.shared.setName("Jason", share: false)
        check(store.renameTeammate("claude", to: "Trace") && names["claude"] == "Trace", "Claude is called Trace in this library")
        let defaultsKeys = ["silo.deck.v1", "room.width.v1", ThemeChoice.storageKey]
        let savedDefaults = defaultsKeys.map { ($0, SilkwireDefaults.store.object(forKey: $0)) }
        defer { for (key, value) in savedDefaults { SilkwireDefaults.store.set(value, forKey: key) } }
        SilkwireDefaults.store.set("", forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(650.0, forKey: "room.width.v1")
        SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()

        let host = NSHostingView(rootView: AnyView(EmptyView()))
        host.frame = CGRect(x: 0, y: 0, width: 1100, height: 1040)
        let window = ProjectScopeWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.appearance = NSAppearance(named: .darkAqua); NSApp.appearance = window.appearance
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        guard !NSApp.isActive, window.frame.maxX < 0, window.frame.maxY < 0 else { throw nativeFailure("Window escaped offscreen protection") }
        host.rootView = AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark))

        func pump(_ seconds: TimeInterval = 0.16) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.008))
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            } while Date() < end
        }
        func wait(_ label: String, seconds: Double = 8, until: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !until() && Date() < end { pump(0.05) }
            if !until() { print("TIMEOUT " + label) }
            pump()
            return until()
        }
        pump(0.6)
        store.connect()
        _ = wait("Bravo connected") { !store.connecting && store.roomSeat("codex", in: bravoRoom.id)?.state == "connected" }

        func sidebarWidth() -> CGFloat {
            func find(_ view: NSView) -> CGFloat? {
                if let split = view as? NSSplitView, let width = split.subviews.first?.frame.width, (200...400).contains(width) { return width }
                return view.subviews.lazy.compactMap { find($0) }.first
            }
            return find(host) ?? 258
        }
        func sidebar() throws -> SidebarWords { try SidebarWords(host, width: sidebarWidth()) }
        func click(x: CGFloat, y: CGFloat) {
            let point = host.convert(NSPoint(x: x, y: host.isFlipped ? y : host.bounds.height - y), to: nil)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                     pressure: kind == .leftMouseDown ? 1 : 0) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.45)
        }
        var landedFromBravo: [UUID] = []   // every room a click on a teammate under Bravo opened
        /// Clicks `text` in Bravo's card (or another card), at the words read off the picture.
        @discardableResult func clickName(_ text: String, inCard card: String) throws -> Bool {
            let words = try sidebar()
            guard let box = words.box(text, inCard: card) else { check(false, "\(text) is in \(card)'s card to click (\(words.lines))"); return false }
            let before = store.conversation.id
            click(x: max(80, box.midX), y: box.midY)
            if card == "Bravo" && text != "Bravo room" {
                _ = wait("the click on \(text) opens a room", seconds: 4) { store.conversation.id != before }
                landedFromBravo.append(store.conversation.id)
            }
            return true
        }
        /// A room as saved now (the open one is read live).
        func saved(_ id: UUID) -> Conversation? { store.conversation.id == id ? store.conversation : store.conversations.first { $0.id == id } }
        func all() -> [Conversation] { store.conversations.map { $0.id == store.conversation.id ? store.conversation : $0 } }
        func oneOnOnes(_ agent: String, in project: Project) -> [Conversation] { all().filter { $0.focusedAgent == agent && $0.projectID == project.id } }
        func field(_ id: UUID) -> AttachmentTextView? { ComposerFocus.field(for: id, in: window) }
        // The offer the sidebar row shows (its help) and gates its click on, for Bravo's row.
        func offer(_ agent: String, _ project: UUID) -> OneOnOneOffer { store.oneOnOneOffer(for: agent, in: project) }
        func offerTarget(_ offer: OneOnOneOffer) -> String {
            switch offer.target {
            case .open(let id): return "open " + id.uuidString
            case .restore(let id): return "restore " + id.uuidString
            case .create: return "create"
            }
        }
        func backToBravo() throws {
            if store.conversation.id != bravoRoom.id { try clickName("Bravo room", inCard: "Bravo") }
            _ = wait("Bravo room open") { store.conversation.id == bravoRoom.id }
        }
        let start = try sidebar()
        keep(start.png, "projects-start-midnight")
        print("    sidebar reads: " + start.lines)
        check(start.box("Trace", inCard: "Bravo") != nil && start.box("Codex", inCard: "Bravo") != nil, "Bravo's card lists Trace and Codex")
        let total = all().count

        // MARK: 6 (drafts). Half-typed in Bravo's team room before any click.
        let typed = "Half-typed note for Bravo"
        if let bravoField = field(bravoRoom.id) {
            window.makeFirstResponder(bravoField)
            bravoField.insertText(typed)
        } else { check(false, "Bravo room's composer is on screen") }

        // MARK: 1. Alpha has Trace's open room, Bravo none: a click under Bravo makes Bravo's own room.
        let offer1 = offer("claude", bravo.id)
        check(offerTarget(offer1) == "create" && offer1.enabled,
              "1. before the click, Trace's offer under Bravo is to make Bravo's room, not to open Alpha's (\(offerTarget(offer1)))")
        check(!offer1.help.localizedCaseInsensitiveContains("archived") && !offer1.help.localizedCaseInsensitiveContains("comes back"),
              "1. the help under Bravo says nothing about bringing a room back (\(offer1.help))")
        try clickName("Trace", inCard: "Bravo")
        _ = wait("a Trace room opens") { store.conversation.focusedAgent == "claude" }
        let bravoTrace = oneOnOnes("claude", in: bravo)
        check(bravoTrace.count == 1 && store.conversation.id == bravoTrace.first?.id && store.conversation.projectID == bravo.id,
              "1. a click on Trace under Bravo opens a new room in Bravo (open: \(store.conversation.title), Project \(store.projects.first { $0.id == store.conversation.projectID }?.name ?? "none"))")
        check(store.conversation.id != alphaTrace.id, "1. it is not Alpha's room with Trace")
        check(store.conversation.messages.isEmpty && store.conversation.draft.isEmpty && (field(store.conversation.id)?.string ?? "") == "",
              "1. Bravo's new room with Trace starts empty, with an empty composer")
        check(saved(alphaTrace.id).map { $0.projectID == alpha.id && !$0.archived && $0.messages.map(\.text) == alphaTrace.messages.map(\.text) && $0.draft == "Alpha draft for Trace" } == true,
              "1. Alpha's room with Trace is untouched: same Project, history and draft")
        check(all().count == total + 1, "1. exactly one room was made (\(all().count - total))")
        let firstBravoTrace = bravoTrace.first?.id
        keep(try sidebar().png, "projects-bravo-trace-midnight")

        // MARK: 2. Clicking again reopens Bravo's room: no duplicates.
        try backToBravo()
        check(saved(bravoRoom.id)?.draft == typed, "2. back in Bravo's team room, the half-typed note is still there (\(saved(bravoRoom.id)?.draft ?? "nil"))")
        let offer2 = offer("claude", bravo.id)
        check(firstBravoTrace.map { offerTarget(offer2) == "open " + $0.uuidString } == true, "2. the offer under Bravo is now Bravo's own room (\(offerTarget(offer2)))")
        try clickName("Trace", inCard: "Bravo")
        _ = wait("Bravo's Trace room reopens") { store.conversation.id == firstBravoTrace }
        check(store.conversation.id == firstBravoTrace && oneOnOnes("claude", in: bravo).count == 1, "2. a second click under Bravo reopens the same Bravo room")
        // The store's own path too (the click when the room isn't showing as a row), three times.
        try backToBravo()
        for _ in 0..<3 { _ = store.openOneOnOne(with: "claude", in: bravo.id) }
        check(store.conversation.id == firstBravoTrace && oneOnOnes("claude", in: bravo).count == 1 && oneOnOnes("claude", in: alpha).count == 1,
              "2. repeated opens never make a second room: one in Bravo, one in Alpha")
        check(all().count == total + 1, "2. still exactly one new room")

        // MARK: 3. Alpha open, Bravo archived: a click under Bravo brings back Bravo's original room.
        if let firstBravoTrace {
            check(store.archiveConversation(firstBravoTrace, archived: true), "3. Bravo's room with Trace is archived")
        }
        try backToBravo()
        let offer3 = offer("claude", bravo.id)
        check(firstBravoTrace.map { offerTarget(offer3) == "restore " + $0.uuidString } == true,
              "3. the offer under Bravo is to bring back Bravo's archived room, not to open Alpha's (\(offerTarget(offer3)))")
        try clickName("Trace", inCard: "Bravo")
        _ = wait("a Trace room opens") { store.conversation.focusedAgent == "claude" }
        check(store.conversation.id == firstBravoTrace && !store.conversation.archived && store.conversation.projectID == bravo.id,
              "3. the click brings back Bravo's original room (open: \(store.conversation.title), Project \(store.projects.first { $0.id == store.conversation.projectID }?.name ?? "none"))")
        check(saved(alphaTrace.id).map { !$0.archived && $0.draft == "Alpha draft for Trace" && $0.messages.count == 2 } == true, "3. Alpha's room with Trace is still open and untouched")
        check(all().count == total + 1, "3. no room was made")

        // MARK: 4 and 5. Alpha archived only, Bravo none: nothing under Bravo offers Alpha's room.
        try backToBravo()
        let offer4 = offer("codex", bravo.id)
        check(offerTarget(offer4) == "create" && offer4.enabled,
              "5. before the click, Codex's offer under Bravo is to make Bravo's room, not to bring back Alpha's archived one (\(offerTarget(offer4)))")
        check(!offer4.help.localizedCaseInsensitiveContains("archived") && !offer4.help.localizedCaseInsensitiveContains("back"),
              "5. Codex's help under Bravo doesn't offer to bring back a room (\(offer4.help))")
        let alphaOffer = offer("codex", alpha.id)
        check(offerTarget(alphaOffer) == "restore " + alphaCodex.id.uuidString, "5. under Alpha, the same teammate's offer is Alpha's archived room (\(offerTarget(alphaOffer)))")
        try clickName("Codex", inCard: "Bravo")
        _ = wait("a Codex room opens") { store.conversation.focusedAgent == "codex" }
        let bravoCodex = oneOnOnes("codex", in: bravo)
        check(bravoCodex.count == 1 && store.conversation.id == bravoCodex.first?.id && store.conversation.id != alphaCodex.id && store.conversation.projectID == bravo.id,
              "4. a click on Codex under Bravo makes Bravo's own room (open: \(store.conversation.title), Project \(store.projects.first { $0.id == store.conversation.projectID }?.name ?? "none"))")
        check(store.conversation.messages.isEmpty && store.conversation.draft.isEmpty, "4. Bravo's room with Codex starts empty")
        check(saved(alphaCodex.id).map { $0.archived && $0.projectID == alpha.id && $0.messages.map(\.text) == alphaCodex.messages.map(\.text) } == true,
              "4. Alpha's archived room with Codex is left alone: still archived, same history")
        check(all().count == total + 2, "4. exactly one more room was made")
        keep(try sidebar().png, "projects-bravo-codex-midnight")

        // MARK: 5. The offer and the click agree, for every row in both cards.
        try backToBravo()
        var agree = true
        var notes: [String] = []
        for agent in ["claude", "codex"] {
            for project in [alpha, bravo] {
                let before = offerTarget(offer(agent, project.id))
                _ = store.openOneOnOne(with: agent, in: project.id)
                let landed = store.conversation
                let ok = landed.focusedAgent == agent && landed.projectID == project.id && !landed.archived
                    && (before == "create" || before.hasSuffix(landed.id.uuidString))
                if !ok { agree = false }
                notes.append("\(agent)@\(project.name): \(before.prefix(8)) → \(landed.title)")
                try backToBravo()
            }
        }
        check(agree, "5. for each teammate under each Project, the click goes exactly where the offer said, and stays in that Project (\(notes.joined(separator: "; ")))")
        check(oneOnOnes("claude", in: alpha).count == 1 && oneOnOnes("claude", in: bravo).count == 1 && oneOnOnes("codex", in: alpha).count == 1 && oneOnOnes("codex", in: bravo).count == 1,
              "5. after all that, one room per teammate per Project")
        check(saved(alphaCodex.id)?.archived == false && saved(alphaCodex.id)?.messages.count == 2, "5. opening Codex under Alpha brought back Alpha's own room, with its history")

        // MARK: 6. Histories, drafts, Project IDs, nothing sent.
        check(saved(bravoRoom.id)?.draft == typed, "6. Bravo's team room still has its half-typed note")
        check(saved(alphaTrace.id)?.draft == "Alpha draft for Trace", "6. Alpha's room with Trace still has its own draft")
        check(saved(alphaRoom.id)?.messages.map(\.text) == alphaRoom.messages.map(\.text) && saved(bravoRoom.id)?.messages.map(\.text) == bravoRoom.messages.map(\.text),
              "6. both team rooms keep their own histories")
        check(all().filter { $0.focusedAgent != nil }.allSatisfy { room in [alpha.id, bravo.id].contains(room.projectID ?? UUID()) }
              && oneOnOnes("claude", in: bravo).allSatisfy { $0.messages.isEmpty } && oneOnOnes("codex", in: bravo).allSatisfy { $0.messages.isEmpty },
              "6. every one-on-one belongs to Alpha or Bravo, and Bravo's new ones are empty")
        let landed = Set(landedFromBravo).compactMap { saved($0) }
        check(landedFromBravo.count == 4 && landed.allSatisfy { $0.projectID == bravo.id && !$0.messages.contains { $0.text.hasPrefix("Alpha") } && !$0.draft.hasPrefix("Alpha") },
              "6. every room a click under Bravo opened (\(landedFromBravo.count) clicks) is Bravo's, with none of Alpha's history or drafts (\(landed.map { room in "\(room.title) in \(store.projects.first { $0.id == room.projectID }?.name ?? "none")" }))")
        check(ProjectScopeTransport.sends.isEmpty, "6. no click sent anything (\(ProjectScopeTransport.sends))")

        // The sidebar wiring: the row's help and the click's gate are this same offer, for the card's Project.
        let app = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
        check(app.contains("openHelp: store.oneOnOneOffer(for: agent, in: project).help"), "the teammate row's help is the offer for that card's Project")
        check(app.contains("let offer = store.oneOnOneOffer(for: agent, in: project)") && app.contains("store.openOneOnOne(with: agent, in: project)"),
              "the click is gated by the same Project's offer and opens in that Project")

        print("OneOnOneProjectTests: \(checks) checks, \(failures) failures")
        if failures > 0 { print("SUITE FAIL: OneOnOneProjectTests"); exit(1) }
        print("SUITE PASS: OneOnOneProjectTests")
    }
}
