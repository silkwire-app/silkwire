import AppKit
import SwiftUI
import Vision
import ImageIO

// Beta 16 combined, brief test 3 (scratch harness, never committed). One disposable SQLite
// library, used by one store, quit (the store is shut down and freed, so the library lock is
// released), then opened again from the same folder. Fixture teammates only: nothing leaves
// the machine, no real library or account is opened.
//
// Session 1: Project Alpha (Eve, Claude, Codex) and Project Bravo (Claude, Codex).
//   - Alpha's team room: a pictures-only message (3 pictures). Eve's 300 KB gateway takes none,
//     Claude (a 1-picture seat) takes the first, Codex takes all three.
//   - Alpha's team room: words Jason typed himself (odd bytes).
//   - Alpha's one-on-one with Claude: a private phrase.
//   - Under Bravo, Codex's one-on-one is made (the store's click path), nothing sent.
// Quit, relaunch.
// Session 2: every seat's first turn in Alpha's team room is a full catch-up.
//   - none / some / all pictures, as the brief lists; Jason's words byte for byte; the private
//     phrase never in the group room.
//   - Real mouse clicks on the sidebar (offscreen window): Claude under Bravo makes Bravo's own
//     one-on-one (Alpha has one, Bravo didn't); Codex under Bravo opens the room made before
//     the relaunch.

@MainActor final class B16Seat: NativeAgentTransport, SeatImageLimited {
    struct Sent { let room: String; let agent: String; let text: String; let attachments: [Attachment] }
    static var log: [Sent] = []
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, room: String
    let imageLimit: SeatImageLimit
    init(_ agent: String, room: String) {
        self.agent = agent; self.room = room.lowercased()
        switch agent {
        case "eve": imageLimit = .openClaw(300_000)
        case "claude": imageLimit = SeatImageLimit(maxCount: 1, maxEach: 2 * 1024 * 1024, maxTotal: nil)
        default: imageLimit = .codex
        }
    }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "fixture-b16-" + agent + "-" + room, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        let images = attachments.filter(\.isImage)
        guard imageLimit.countFits(images.count), images.allSatisfy({ imageLimit.eachFits($0.byteCount) }),
              imageLimit.totalFits(images.reduce(0) { $0 + $1.byteCount }) else { throw nativeInputRefusal("Fixture: over this seat's limit. Nothing sent.") }
        Self.log.append(Sent(room: room, agent: agent, text: text, attachments: attachments))
        Task { @MainActor in self.eventHandler?(.delta("Reply from " + self.agent)); self.eventHandler?(.finished(status: "completed", message: nil)) }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

private final class B16Window: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct B16Words {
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
        words.filter {
            let line = $0.0.trimmingCharacters(in: .whitespaces)
            return line.compare(text, options: [.caseInsensitive]) == .orderedSame || line.lowercased().hasPrefix(text.lowercased() + " ")
        }.map(\.1).sorted { $0.minY < $1.minY }
    }
    /// `text` in the card headed `card`: the first one below the card's Project row.
    func box(_ text: String, inCard card: String) -> CGRect? {
        guard let header = boxes(card).first else { return nil }
        return boxes(text).first { $0.minY > header.maxY }
    }
    var lines: String { words.map(\.0).joined(separator: " | ") }
}

@main struct Beta16RelaunchTests {
    static func noisePNG(_ width: Int, _ height: Int, _ name: String, seed start: UInt64, block: Int = 2) throws -> Attachment {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let raw = context.data else { throw nativeFailure("no bitmap") }
        let pixels = raw.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var seed = start
        let across = (width + block - 1) / block
        var colors = [UInt8](repeating: 0, count: across * ((height + block - 1) / block) * 4)
        for index in colors.indices { seed = seed &* 6364136223846793005 &+ 1442695040888963407; colors[index] = UInt8(truncatingIfNeeded: seed >> 56) }
        for y in 0..<height { for x in 0..<width { let b = ((y / block) * across + x / block) * 4; for c in 0..<4 { pixels[(y * width + x) * 4 + c] = colors[b + c] } } }
        let data = NSMutableData()
        guard let image = context.makeImage(), let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { throw nativeFailure("no png") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw nativeFailure("png failed") }
        return Attachment(name: name, mimeType: "image/png", data: data as Data)
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ name: String) {
            checks += 1
            if ok { print("PASS " + name) } else { failures += 1; print("FAIL: " + name) }
        }
        func wait(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !predicate() && Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
            if !predicate() { print("TIMEOUT " + label) }
            return predicate()
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApp.setActivationPolicy(.prohibited)
        let files = FileManager.default
        guard let configuredTemp = ProcessInfo.processInfo.environment["TMPDIR"] else { throw nativeFailure("Run through Scripts/test.swift") }
        let temp = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: configuredTemp))
        guard temp.path.hasPrefix("/private/tmp/") || temp.path.hasPrefix("/private/var/folders/") else { throw nativeFailure("Synthetic temp folder only") }
        let root = temp.appendingPathComponent("Beta16Relaunch-" + UUID().uuidString)
        let library = root.appendingPathComponent("Library")
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_BETA16_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }
        func keep(_ data: Data?, _ name: String) { if let shots, let data { try? data.write(to: shots.appendingPathComponent(name + ".png")) } }

        AgentBriefing.folderOverride = library.appendingPathComponent("About You"); try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        SetupModel.folderOverride = library.appendingPathComponent("Setup")
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()
        try SetupModel.shared.setName("Jason", share: false)
        let user = UserIdentity.prompt
        print("INFO the user is named in notices as: \(user)")

        // MARK: Fixture library (seeded once as JSON, then opened as SQLite)
        func project(_ name: String, _ team: [String]) -> Project {
            var project = Project(); project.name = name; project.participants = team; project.autoPlaceholder = false; project.expanded = true
            return project
        }
        let alpha = project("Alpha", ["eve", "claude", "codex"]), bravo = project("Bravo", ["claude", "codex"])
        var alphaTeam = Conversation(); alphaTeam.projectID = alpha.id; alphaTeam.title = "Alpha team"; alphaTeam.roomMembers = alpha.participants; alphaTeam.recipient = "team"
        var alphaClaude = Conversation(); alphaClaude.projectID = alpha.id; alphaClaude.title = "Claude · one on one"; alphaClaude.focusedAgent = "claude"; alphaClaude.recipient = "claude"; alphaClaude.roomMembers = ["claude"]
        alphaClaude.updatedAt = Date(timeIntervalSinceNow: -600)
        var bravoTeam = Conversation(); bravoTeam.projectID = bravo.id; bravoTeam.title = "Bravo team"; bravoTeam.roomMembers = bravo.participants; bravoTeam.recipient = "team"
        bravoTeam.updatedAt = Date(timeIntervalSinceNow: -1200)
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = true; preferences.completionChime = false; preferences.grok.created = false
        var workspace = ConversationWorkspace(activeID: alphaTeam.id, conversations: [alphaTeam, alphaClaude, bravoTeam], projects: [alpha, bravo], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: library)
        func open() -> ConversationStore {
            ConversationStore(directory: library, transportFactory: { agent, room in B16Seat(agent, room: room) }, environment: environment, workspaceSandbox: environment, sqlite: true)
        }

        let pictures = try (1...3).map { try noisePNG(860, 660, "photo-\($0).png", seed: UInt64(900 + $0)) }
        let names3 = pictures.map(\.name)
        let filler = "Please review the attached files."
        let header = NativeRoom.currentRequestHeader
        let typed1 = "Typed by Jason: café ☕️  two spaces,\n\tthen a tab line — «quotes» \"straight\" 'single' \\ backslash, emoji 👩🏽‍💻, trailing space "
        let typed2 = filler   // after the relaunch Jason types Silkwire's own words himself
        let privatePhrase = "PRIVATE-ONLY-TO-CLAUDE marigold-quasar-2716"
        let teamRoom = alphaTeam.id.uuidString.lowercased()
        func groupSends() -> [B16Seat.Sent] { B16Seat.log.filter { $0.room == teamRoom } }
        func split(_ text: String) -> (history: String, current: String) {
            let parts = text.components(separatedBy: header)
            return (parts.first ?? "", parts.count > 1 ? parts.dropFirst().joined(separator: header) : "")
        }
        let noneNote = "[Silkwire, for you only: 3 of 3 images from \(user) weren't delivered to you (size limit): " + names3.joined(separator: ", ") + "."
        let someNote = "[Silkwire, for you only: 2 of 3 images from \(user) weren't delivered to you (1-image limit): photo-2.png, photo-3.png."
        var bravoCodexID: UUID?

        // MARK: Session 1
        weak var firstStore: ConversationStore?
        do {
            let store = open()
            firstStore = store
            check(store.storageError == nil, "session 1: the disposable library opens as SQLite (\(store.storageError ?? "no error"))")
            await store.start()
            check(await wait("session 1 connects") { !store.connecting && alpha.participants.allSatisfy { store.seats[$0]?.state == "connected" } }, "session 1: Eve, Claude and Codex connect in Alpha's team room")
            // Pictures only.
            store.conversation.draft = ""
            for item in pictures { try store.addAttachment(item) }
            store.send()
            check(await wait("pictures-only round") { !store.busy && groupSends().count == 3 }, "session 1: the pictures-only round reaches all three seats")
            let first = Dictionary(groupingSorted: groupSends())
            check(first["eve"]?.attachments.isEmpty == true && first["eve"].map { split($0.text).current.contains(SeatImageFit.turnLine("3 of 3 images from \(user) weren't delivered (size limit): " + names3.joined(separator: ", ") + ".")) } == true
                  && first["eve"].map { !$0.text.contains(filler) } == true, "session 1: Eve gets no picture, her turn names all three files and has no 'attached files' sentence")
            check(first["claude"]?.attachments.map(\.name) == ["photo-1.png"] && first["claude"].map { split($0.text).current.hasPrefix("\n" + filler + "\n") } == true,
                  "session 1: Claude gets photo-1 and the sentence")
            check(first["codex"]?.attachments.map(\.name) == names3 && first["codex"].map { !$0.text.contains("SILKWIRE DELIVERY NOTICE") } == true, "session 1: Codex gets all three, no notice")
            // Words Jason typed.
            store.conversation.draft = typed1
            store.send()
            check(await wait("typed round") { !store.busy && groupSends().count == 6 }, "session 1: the typed message reaches all three seats")
            for sent in groupSends().suffix(3) {
                check(split(sent.text).current.hasPrefix("\n" + typed1 + "\n"), "session 1: \(sent.agent) gets Jason's typed words byte for byte")
            }
            // The private phrase, in Alpha's one-on-one with Claude.
            check(store.selectConversation(alphaClaude.id), "session 1: Alpha's one-on-one with Claude opens")
            check(await wait("one-on-one connects") { !store.connecting && store.seats["claude"]?.state == "connected" }, "session 1: Claude connects in the one-on-one")
            store.conversation.draft = privatePhrase
            store.send()
            check(await wait("private round") { !store.busy && B16Seat.log.contains { $0.room == alphaClaude.id.uuidString.lowercased() && $0.text.contains(privatePhrase) } },
                  "session 1: the private phrase reaches Claude in the one-on-one (positive control)")
            // Codex's one-on-one under Bravo, through the same call the sidebar click makes.
            let before = store.conversations.count
            check(store.openOneOnOne(with: "codex", in: bravo.id), "session 1: a click on Codex under Bravo makes Bravo's one-on-one")
            bravoCodexID = store.conversation.focusedAgent == "codex" && store.conversation.projectID == bravo.id ? store.conversation.id : nil
            _ = await wait("room saved") { store.conversations.count == before + 1 }
            check(bravoCodexID != nil && store.conversation.messages.isEmpty, "session 1: it is in Bravo, with Codex, and empty")
            check(store.selectConversation(alphaTeam.id), "session 1: back to Alpha's team room before quitting")
            check(await store.saveDurably(), "session 1: saves durably")
            store.shutdown()
        }
        for _ in 0..<50 where firstStore != nil { try? await Task.sleep(for: .milliseconds(100)) }
        check(firstStore == nil, "quit: the first store is freed (its library lock is released)")
        let listing = (try? files.contentsOfDirectory(atPath: library.path)) ?? []
        print("INFO rooms the seats were made for: \(Set(B16Seat.log.map(\.room)).sorted()) · Alpha team \(teamRoom)")
        print("INFO library folder after quit: \(listing.sorted())")
        check(listing.contains { $0.hasSuffix(".sqlite") || $0 == "SQLite Library" }, "quit: the library holds SQLite storage")

        // MARK: Session 2 (relaunch: the same folder)
        let sentBefore = B16Seat.log.count
        let store = open()
        defer { store.shutdown() }
        check(store.storageError == nil, "relaunch: the same library opens (\(store.storageError ?? "no error"))")
        check(store.conversation.id == alphaTeam.id && store.conversations.count == 4, "relaunch: Alpha's team room is open again; 4 rooms saved")
        let savedUser = store.conversation.messages.filter { $0.author == ReplyScroll.userAuthor }
        check(savedUser.count == 2 && savedUser[0].text == filler && savedUser[0].textIsFiller == true && savedUser[1].text == typed1 && savedUser[1].textIsFiller != true,
              "relaunch: Jason's typed words come back byte for byte; only the pictures-only message is marked as Silkwire's words")
        check(savedUser.first?.imagesMissed?["eve"] != nil && savedUser.first?.imagesMissed?["claude"] != nil && savedUser.first?.imagesMissed?["codex"] == nil,
              "relaunch: the saved message still records who missed pictures (Eve, Claude; not Codex)")
        await store.start()
        check(await wait("session 2 connects") { !store.connecting && alpha.participants.allSatisfy { store.seats[$0]?.state == "connected" } }, "session 2: all three reconnect")
        store.conversation.draft = typed2
        store.send()
        check(await wait("catch-up round") { !store.busy && B16Seat.log.count == sentBefore + 3 }, "session 2: the round reaches all three seats")
        let catchUp = Dictionary(groupingSorted: Array(B16Seat.log.suffix(from: sentBefore)))
        for agent in ["eve", "claude", "codex"] {
            let text = catchUp[agent]?.text ?? ""
            check(split(text).history.contains("Typed by Jason: caf"), "session 2: \(agent)'s first turn after the relaunch is a full catch-up (it replays earlier messages)")
            check(split(text).current.hasPrefix("\n" + typed2 + "\n"), "session 2: \(agent) gets Jason's typed words byte for byte, though they are Silkwire's sentence")
        }
        let eveHistory = split(catchUp["eve"]?.text ?? "").history, claudeHistory = split(catchUp["claude"]?.text ?? "").history, codexHistory = split(catchUp["codex"]?.text ?? "").history
        print("INFO Eve's catch-up history: …" + String(eveHistory.suffix(900)))
        print("INFO Claude's catch-up history: …" + String(claudeHistory.suffix(900)))
        check(eveHistory.contains(noneNote), "catch-up, NONE received (Eve): the notice names every file")
        check(!eveHistory.contains(filler), "catch-up, NONE received (Eve): no Silkwire \"\(filler)\" sentence")
        check(claudeHistory.contains(someNote) && !claudeHistory.contains("photo-1.png"), "catch-up, SOME received (Claude): a notice naming the rest (photo-2, photo-3), not photo-1")
        check(claudeHistory.contains(filler), "catch-up, SOME received (Claude): keeps the sentence")
        check(!codexHistory.contains("for you only") && !codexHistory.contains("weren't delivered"), "catch-up, ALL received (Codex): no notice")
        check(codexHistory.contains(filler), "catch-up, ALL received (Codex): the sentence as sent")
        let groupTexts = groupSends().map(\.text)
        check(groupSends().count == 9 && !groupTexts.contains { $0.contains(privatePhrase) }, "the private phrase is in none of the 9 group-room turns (both sessions)")
        check(!store.conversation.messages.contains { $0.text.contains(privatePhrase) }, "the private phrase is in none of Alpha's group-room messages")
        check(!B16Seat.log.filter { $0.room != alphaClaude.id.uuidString.lowercased() }.contains { $0.text.contains(privatePhrase) }, "the private phrase reached no room but Alpha's one-on-one")

        // MARK: Session 2: real sidebar clicks under Bravo
        let defaultsKeys = ["silo.deck.v1", "room.width.v1", ThemeChoice.storageKey]
        let savedDefaults = defaultsKeys.map { ($0, SilkwireDefaults.store.object(forKey: $0)) }
        defer { for (key, value) in savedDefaults { SilkwireDefaults.store.set(value, forKey: key) } }
        SilkwireDefaults.store.set("", forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(650.0, forKey: "room.width.v1")
        SilkwireDefaults.store.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        AppearanceFollow.shared.applySaved()
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        host.frame = CGRect(x: 0, y: 0, width: 1100, height: 1040)
        let window = B16Window(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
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
        func until(_ seconds: Double = 8, _ predicate: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !predicate() && Date() < end { pump(0.05) }
            pump(); return predicate()
        }
        pump(0.8)
        func sidebarWidth() -> CGFloat {
            func find(_ view: NSView) -> CGFloat? {
                if let split = view as? NSSplitView, let width = split.subviews.first?.frame.width, (200...400).contains(width) { return width }
                return view.subviews.lazy.compactMap { find($0) }.first
            }
            return find(host) ?? 258
        }
        func click(_ box: CGRect) {
            let point = host.convert(NSPoint(x: box.midX, y: host.isFlipped ? box.midY : host.bounds.height - box.midY), to: nil)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.45)
        }
        let start = try B16Words(host, width: sidebarWidth())
        keep(start.png, "relaunch-sidebar-before-clicks")
        print("INFO sidebar after relaunch: \(start.lines)")
        let roomsBefore = Set(store.conversations.map(\.id))
        if let box = start.box("Claude", inCard: "Bravo") {
            click(box)
            _ = until { store.conversation.projectID == bravo.id && store.conversation.focusedAgent == "claude" }
            check(store.conversation.projectID == bravo.id && store.conversation.focusedAgent == "claude" && store.conversation.id != alphaClaude.id && !roomsBefore.contains(store.conversation.id),
                  "after the relaunch, Claude clicked under Bravo opens Bravo's own new one-on-one, not Alpha's (opened: \(store.conversation.title), Project \(store.projects.first { $0.id == store.conversation.projectID }?.name ?? "none"))")
            check(store.conversations.first { $0.id == alphaClaude.id }.map { $0.projectID == alpha.id && $0.messages.contains { $0.text == privatePhrase } } == true, "Alpha's one-on-one with Claude is unchanged")
        } else { check(false, "found Claude under Bravo in the sidebar (\(start.lines))") }
        let afterClaude = try B16Words(host, width: sidebarWidth())
        keep(afterClaude.png, "relaunch-sidebar-after-bravo-claude")
        if let box = afterClaude.box("Codex", inCard: "Bravo") {
            click(box)
            _ = until { store.conversation.id == bravoCodexID }
            check(bravoCodexID != nil && store.conversation.id == bravoCodexID && store.conversation.projectID == bravo.id,
                  "after the relaunch, Codex clicked under Bravo opens the Bravo one-on-one made before the quit (opened: \(store.conversation.title))")
        } else { check(false, "found Codex under Bravo in the sidebar (\(afterClaude.lines))") }
        check(B16Seat.log.count == sentBefore + 3, "the clicks sent nothing")

        print("Beta16RelaunchTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}

private extension Dictionary where Key == String, Value == B16Seat.Sent {
    /// The last send per seat.
    init(groupingSorted sends: [B16Seat.Sent]) {
        self.init()
        for sent in sends { self[sent.agent] = sent }
    }
}
