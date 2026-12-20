import AppKit
import SwiftUI
import Vision

@MainActor private final class RoomLightsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var sends = 0
    let key: String

    init(agent: String, room: String) { key = room + "/" + agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-" + key)
        identity = value
        return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sends += 1
        eventHandler?(.delta("Synthetic progress received."))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic room lights account check") }

    func question(_ text: String) {
        eventHandler?(.replace("Synthetic handoff for review. <<ASK_JASON {\"question\":\"\(text)\",\"choices\":[\"Ship it\",\"Hold\"]}>>"))
        eventHandler?(.finished(status: "completed", message: nil))
    }

    func disconnect() { eventHandler?(.disconnected(message: "Synthetic connection dropped", uncertain: false)) }
}

private final class RoomLightsWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor private final class RoomLightsFixture {
    let project: Project
    let collaboration: Conversation
    let eve: Conversation
    let claude: Conversation
    let codex: Conversation
    let reference: Conversation
    let store: ConversationStore
    let root: URL
    let window: RoomLightsWindow
    let host: NSHostingView<AnyView>
    let notifications = CompletionNotifications()
    let shots: URL?
    private let transports: NSMutableDictionary
    private let defaults: [(String, Any?)]

    init() throws {
        let files = FileManager.default
        let process = ProcessInfo.processInfo.environment
        guard let configuredTemp = process["TMPDIR"], let configuredLibrary = process["SILKWIRE_DEV_DATA"] else {
            throw nativeFailure("Run through Scripts/test.swift with its synthetic fixture root")
        }
        let temp = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath: configuredTemp))
        let library = URL(fileURLWithPath: configuredLibrary)
        let current = WorkspaceEnvironment.current.library
        guard try NativeTemporaryDirectory.canonical(library.deletingLastPathComponent()).path == temp.path,
              library.path == current.path,
              temp.path.hasPrefix("/private/tmp/") || temp.path.hasPrefix("/private/var/folders/") else {
            throw nativeFailure("The app-wide fixture paths must also point at synthetic data")
        }
        root = temp.appendingPathComponent("RoomLights-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let configuredShots = ProcessInfo.processInfo.environment["SILKWIRE_ROOM_LIGHTS_SHOTS"]
        shots = configuredShots.map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }
        var project = Project()
        project.name = "Observatory"
        project.participants = ["eve", "claude", "codex"]
        project.autoPlaceholder = false
        project.expanded = true
        self.project = project
        func room(_ title: String, agent: String? = nil) -> Conversation {
            var room = Conversation()
            room.title = title
            room.projectID = project.id
            room.focusedAgent = agent
            room.recipient = agent ?? "team"
            room.roomMembers = agent.map { [$0] } ?? project.participants
            room.messages = [Message(author: "Jason", text: "Review the synthetic observing plan.", state: "sent")]
            return room
        }
        var rooms = [room("Collaboration"), room("Eve room", agent: "eve"), room("Claude room", agent: "claude"),
                     room("Codex room", agent: "codex"), room("Reference")]
        // Eve can drop out of the Codex room while Codex's independent reply remains stalled.
        rooms[3].focusedAgent = nil
        rooms[3].roomMembers = ["codex", "eve"]
        for index in rooms.indices { rooms[index].updatedAt = Date(timeIntervalSinceNow: Double(-index * 600)) }
        collaboration = rooms[0]; eve = rooms[1]; claude = rooms[2]; codex = rooms[3]; reference = rooms[4]
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = false
        preferences.backgroundRoom = true
        preferences.completionChime = false
        preferences.grok.created = false
        preferences.localOpenClawDisplayName = "Eve"
        var workspace = ConversationWorkspace(activeID: rooms[0].id, conversations: rooms, projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let records = NSMutableDictionary()
        transports = records
        store = ConversationStore(directory: root, transportFactory: { agent, room in
            let transport = RoomLightsTransport(agent: agent, room: room)
            records[transport.key] = transport
            return transport
        }, environment: environment, workspaceSandbox: environment, sqlite: false)
        guard store.storageError == nil else { throw nativeFailure("Synthetic library failed to load") }
        AgentBriefing.folderOverride = root.appendingPathComponent("About You"); try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder) // already answered the Beta name notice
        SetupModel.folderOverride = root.appendingPathComponent("Setup")
        try SetupModel.persist(SetupState(completed: true))
        SetupModel.shared.reload()
        try SetupModel.shared.setName("Jason", share: false)
        let keys = ["silo.deck.v1", "room.width.v1", ThemeChoice.storageKey]
        defaults = keys.map { ($0, SilkwireDefaults.store.object(forKey: $0)) }
        SilkwireDefaults.store.set("", forKey: "silo.deck.v1")
        SilkwireDefaults.store.set(650.0, forKey: "room.width.v1")
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        self.host = host
        host.frame = CGRect(x: 0, y: 0, width: 1100, height: 930)
        window = RoomLightsWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        applyTheme(.dark)
        guard !NSApp.isActive, window.frame.maxX < 0, window.frame.maxY < 0 else { throw nativeFailure("Window escaped offscreen protection") }
    }

    func close() {
        window.close()
        store.shutdown()
        for (key, value) in defaults { SilkwireDefaults.store.set(value, forKey: key) }
        try? FileManager.default.removeItem(at: root)
    }

    func applyTheme(_ color: ColorScheme) {
        let theme: ThemeChoice = color == .dark ? .midnight : .parchment
        SilkwireDefaults.store.set(theme.rawValue, forKey: ThemeChoice.storageKey)
        let appearance = NSAppearance(named: color == .dark ? .darkAqua : .aqua)
        NSApp.appearance = appearance
        window.appearance = appearance
        host.rootView = AnyView(ConversationView(store: store, notifications: notifications)
            .environment(\.colorScheme, color))
        pump(0.45)
    }

    func transport(_ room: Conversation, _ agent: String) -> RoomLightsTransport? {
        transports[room.id.uuidString.lowercased() + "/" + agent] as? RoomLightsTransport
    }

    func pump(_ seconds: TimeInterval = 0.16) {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.008))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        } while Date() < end
    }

    func wait(_ label: String, seconds: Double = 8, until: () -> Bool) throws {
        let end = Date().addingTimeInterval(seconds)
        while !until() && Date() < end { pump(0.05) }
        guard until() else { throw nativeFailure("Fixture timed out: " + label) }
        print("FIXTURE " + label)
        pump()
    }

    func snapshot(readText: Bool = true) throws -> RoomLightsSnapshot {
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw nativeFailure("Missing sidebar capture") }
        host.cacheDisplay(in: host.bounds, to: image)
        func sidebar(in view: NSView) -> CGFloat? {
            if let split = view as? NSSplitView, let width = split.subviews.first?.frame.width, (225...350).contains(width) { return width }
            return view.subviews.lazy.compactMap { sidebar(in: $0) }.first
        }
        return try RoomLightsSnapshot(image: image, width: host.bounds.width, sidebarWidth: sidebar(in: host) ?? 258, readText: readText)
    }

    func greenLightSamples(_ room: String, in frame: RoomLightsSnapshot, count: Int, interval: Double) throws -> [CGFloat] {
        guard let box = frame.box(room) else { return [] }

        // An offscreen bitmap captures the layer's model. The presentation layer is what
        // Core Animation is actually fading. Locate it at the room row in the real view.
        func presentationGreen(in view: NSView) -> CGFloat? {
            let bounds = host.convert(view.bounds, from: view)
            let y = host.isFlipped ? bounds.midY : host.bounds.height - bounds.midY
            if (43...60).contains(bounds.midX), abs(y - box.midY) < 8,
               let dot = view.layer?.sublayers?.first(where: { $0.animation(forKey: "sidebar-room-light-opacity") != nil }),
               let presented = dot.presentation(), let background = presented.backgroundColor,
               let color = NSColor(cgColor: background)?.usingColorSpace(.deviceRGB) {
                let green = min(color.greenComponent - color.redComponent, color.greenComponent - color.blueComponent)
                return max(0, green) * CGFloat(presented.opacity)
            }
            return view.subviews.lazy.compactMap { presentationGreen(in: $0) }.first
        }

        var samples: [CGFloat] = []
        for _ in 0..<count {
            // Polish 1: only a real pulsing layer on the row counts (no circle, no sample).
            if let green = presentationGreen(in: host) { samples.append(green) }
            pump(interval)
        }
        return samples
    }

    func click(x: CGFloat, yFromTop: CGFloat) throws {
        let y = host.isFlipped ? yFromTop : host.bounds.height - yFromTop
        let point = host.convert(NSPoint(x: x, y: y), to: nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseDown ? 1 : 0) else { throw nativeFailure("Missing private click") }
            NSApp.postEvent(event, atStart: false)
        }
        pump(0.45)
    }

    func clickRoom(_ name: String) throws {
        guard let box = try snapshot().box(name) else { throw nativeFailure("Room title missing from sidebar: " + name) }
        try click(x: max(80, box.midX), yFromTop: box.midY)
    }

    func save(_ frame: RoomLightsSnapshot, _ filename: String, sidebarOnly: Bool = true) throws {
        guard let shots else { return }
        let image = sidebarOnly ? frame.sidebar : frame.image.cgImage
        guard let image, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw nativeFailure("Missing PNG for " + filename)
        }
        try data.write(to: shots.appendingPathComponent(filename + ".png"), options: .atomic)
    }
}

private struct RoomLightsSnapshot {
    let image: NSBitmapImageRep
    let sidebar: CGImage
    let sidebarWidth: CGFloat
    let scale: CGFloat
    let words: [(String, CGRect)]

    init(image: NSBitmapImageRep, width: CGFloat, sidebarWidth: CGFloat, readText: Bool) throws {
        self.image = image
        let scale = CGFloat(image.pixelsWide) / width
        self.scale = scale
        self.sidebarWidth = sidebarWidth
        guard let crop = image.cgImage?.cropping(to: CGRect(x: 0, y: 0, width: sidebarWidth * scale, height: CGFloat(image.pixelsHigh))) else {
            throw nativeFailure("Could not crop sidebar")
        }
        sidebar = crop
        words = readText ? try Self.read(crop, scale: scale) : []
    }

    static func read(_ image: CGImage, scale: CGFloat = 1) throws -> [(String, CGRect)] {
        let request = VNRecognizeTextRequest()
        // The CPU path also works in a parked test process with no neural accelerator access.
        request.revision = VNRecognizeTextRequestRevision2
        request.recognitionLevel = .accurate
        request.usesCPUOnly = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        let width = CGFloat(image.width) / scale, height = CGFloat(image.height) / scale
        return (request.results ?? []).compactMap { result in
            guard let recognized = result.topCandidates(1).first?.string else { return nil }
            let box = result.boundingBox
            return (recognized, CGRect(x: box.minX * width, y: (1 - box.maxY) * height,
                                       width: box.width * width, height: box.height * height))
        }
    }

    func box(_ text: String) -> CGRect? {
        words.first {
            $0.0.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                .compare(text, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }?.1
    }

    func contains(_ text: String) -> Bool {
        words.contains { $0.0.localizedCaseInsensitiveContains(text) }
    }

    /// Polish 1 (Jason, Nov 30): room rows have no status circle; the subtitle carries status.
    /// The strongest green, red or amber anywhere left of the room's title on its row (0 = none).
    func circle(_ room: String) -> CGFloat {
        guard let box = box(room), box.minX > 9 else { return -1 }
        let bounds = CGRect(x: 6, y: box.midY - 7, width: box.minX - 9, height: 14)
        var score: CGFloat = 0
        for y in Int(bounds.minY * scale)..<Int(bounds.maxY * scale) {
            for x in Int(bounds.minX * scale)..<Int(bounds.maxX * scale) {
                guard x >= 0, y >= 0, let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let r = color.redComponent, g = color.greenComponent, b = color.blueComponent
                score = max(score, min(g - r, g - b), min(r - g, r - b), min(r - b, g - b))
            }
        }
        return score
    }

    func light(_ room: String, box knownBox: CGRect? = nil, _ channel: String) -> CGFloat {
        guard let box = knownBox ?? box(room) else { return -1 }
        let bounds = CGRect(x: 43, y: box.midY - 7, width: 17, height: 14)
        var score: CGFloat = 0
        for y in Int(bounds.minY * scale)..<Int(bounds.maxY * scale) {
            for x in Int(bounds.minX * scale)..<Int(bounds.maxX * scale) {
                guard x >= 0, y >= 0, let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let r = color.redComponent, g = color.greenComponent, b = color.blueComponent
                let value: CGFloat
                switch channel {
                case "green": value = min(g - r, g - b)
                case "red": value = min(r - g, r - b)
                case "amber": value = min(r - b, g - b)
                default: value = max(r, g, b) - min(r, g, b) < 0.065 ? 1 - abs(0.56 - g) * 7 : 0
                }
                score = max(score, value)
            }
        }
        return score
    }
}

@main struct RoomLightsTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApp.setActivationPolicy(.prohibited)
        let fixture = try RoomLightsFixture()
        defer { fixture.close() }
        let store = fixture.store
        let collab = fixture.collaboration, eve = fixture.eve, claude = fixture.claude, codex = fixture.codex
        var failures = 0
        func check(_ ok: Bool, _ name: String) {
            if ok { print("PASS " + name) }
            else { failures += 1; print("FAIL " + name) }
        }
        func state(_ room: Conversation, _ agent: String) -> String? { store.roomSeat(agent, in: room.id)?.state }
        func keepPanes(_ rooms: [Conversation]) { store.showPanes(rooms.map(\.id)) }
        func send(in room: Conversation, text: String) {
            store.setDraft(text, for: room.id)
            store.inRoom(room.id) { store.send() }
        }

        try captureState(fixture, named: "inactive")
        store.connect()
        try fixture.wait("Collaboration connected") { !store.connecting && state(collab, "eve") == "connected" }
        keepPanes([eve, claude, codex])
        try fixture.wait("Eve, Claude and Codex connected in their own rooms") {
            state(eve, "eve") == "connected" && state(claude, "claude") == "connected" &&
                state(codex, "codex") == "connected" && state(codex, "eve") == "connected"
        }
        let ready = try fixture.snapshot()
        try captureState(fixture, named: "ready")
        check(ready.circle("Collaboration") < 0.08 && !ready.contains("Saved on this Mac") && !ready.contains("Connected"),
              "healthy room and participants are single-line, with no status circle (Polish 1) (\(ready.circle("Collaboration")))")

        // Eve is warm and hidden at the moment the real NativeRoom connection event arrives.
        keepPanes([claude, codex])
        fixture.pump()
        let eveTransport = fixture.transport(eve, "eve")
        guard eveTransport != nil, state(eve, "eve") == "connected", !store.paneRooms.contains(eve.id) else {
            throw nativeFailure("Expected a warm Eve room with no visible pane")
        }
        eveTransport?.disconnect()
        fixture.pump(0.55)
        let red = try fixture.snapshot()
        // focused-update-1: the row shows whole-room status. Eve is the Eve room's only member,
        // so nobody there can be reached and the row is red (it no longer names one person).
        let redCorrect = red.contains("Nobody connected here") && red.circle("Eve room") < 0.08
        try captureState(fixture, named: "problem")
        keepPanes([eve, claude, codex])
        try fixture.wait("Eve connected again while Collaboration remains selected") { state(eve, "eve") == "connected" }
        let recovered = try fixture.snapshot()
        check(redCorrect && !recovered.contains("Nobody connected here") && recovered.circle("Eve room") < 0.08 && store.conversation.id == collab.id,
              "hidden Eve disconnects independently and recovers before being selected")
        send(in: eve, text: "Please ask Jason for an observing decision.")
        try fixture.wait("Eve's question turn starts") { fixture.transport(eve, "eve")?.sends == 1 }
        keepPanes([claude, codex])
        fixture.transport(eve, "eve")?.question("Approve the hidden observing plan?")
        try fixture.wait("Eve leaves a question in her hidden room") {
            store.savedConversation(eve.id)?.messages.contains(where: { $0.ask?.isOpen == true }) == true
        }
        guard let eveQuestion = store.savedConversation(eve.id)?.messages.first(where: { $0.ask?.isOpen == true })?.id else {
            throw nativeFailure("Synthetic hidden question missing")
        }
        func eveAsk() -> JasonAsk? {
            store.savedConversation(eve.id)?.messages.first(where: { $0.id == eveQuestion })?.ask
        }
        func eveHidden() -> Bool {
            store.conversation.id == collab.id && !store.paneRooms.contains(eve.id)
        }
        let hiddenBeforeDrop = eveHidden() && state(eve, "eve") == "connected"
        fixture.transport(eve, "eve")?.disconnect()
        fixture.pump(0.35)
        let pendingRed = try fixture.snapshot()
        let redWithQuestion = eveHidden() && eveAsk()?.isOpen == true && pendingRed.contains("Nobody connected here") &&
            pendingRed.circle("Eve room") < 0.08 && !pendingRed.contains("Waiting on you: Eve")

        keepPanes([eve, claude, codex])
        try fixture.wait("Eve reconnects with her question unanswered") {
            state(eve, "eve") == "connected" && store.columnState(eve.id)?.connecting == false
        }
        keepPanes([claude, codex])
        fixture.pump()
        let pendingReconnect = try fixture.snapshot()
        let pendingSamples = try fixture.greenLightSamples("Eve room", in: pendingReconnect, count: 12, interval: 0.17)
        let resumedPulse = eveHidden() && eveAsk()?.isOpen == true && pendingReconnect.contains("Waiting on you: Eve") &&
            !pendingReconnect.contains("Nobody connected here") && pendingSamples.isEmpty

        keepPanes([eve, claude, codex])
        try fixture.wait("Eve is ready to receive Jason's answer") {
            state(eve, "eve") == "connected" && store.columnState(eve.id)?.connecting == false
        }
        store.answerAsk(eveQuestion, with: "Ship it", in: eve.id)
        try fixture.wait("Eve receives Jason's answer") { eveAsk()?.answer == "Ship it" }
        fixture.transport(eve, "eve")?.eventHandler?(.finished(status: "completed", message: nil))
        fixture.pump()
        keepPanes([claude, codex])
        fixture.pump()
        let closedQuestion = try fixture.snapshot()
        let answeredSamples = try fixture.greenLightSamples("Eve room", in: closedQuestion, count: 12, interval: 0.17)
        let steadyAfterAnswer = eveHidden() && !closedQuestion.contains("Waiting on you: Eve") &&
            store.sidebarRoomActivity(store.savedConversation(eve.id)!).steady.light == .unread && closedQuestion.contains("Unread reply")
        print("RECONNECT hidden before drop=\(hiddenBeforeDrop) red=\(redWithQuestion) pulse=\(resumedPulse) steady=\(steadyAfterAnswer)")
        print("RECONNECT waiting green samples \(pendingSamples.map { String(format: "%.2f", $0) }.joined(separator: ", "))")
        print("RECONNECT answered green samples \(answeredSamples.map { String(format: "%.2f", $0) }.joined(separator: ", "))")
        check(hiddenBeforeDrop && redWithQuestion && resumedPulse && steadyAfterAnswer,
              "hidden room says Nobody connected here, says Waiting on you again on reconnect (no light, Polish 1), then retains unread after answer delivery")

        keepPanes([eve, claude, codex])
        try fixture.wait("Eve reconnects for the independent menu check") { state(eve, "eve") == "connected" }
        fixture.transport(eve, "eve")?.disconnect()
        fixture.pump(0.35)

        send(in: claude, text: "Can you hand off the observing plan?")
        try fixture.wait("Claude's reply received real progress") { fixture.transport(claude, "claude")?.sends == 1 }
        fixture.transport(claude, "claude")?.question("Approve the observing plan?")
        try fixture.wait("Claude's real reply produced an open question") {
            store.savedConversation(claude.id)?.messages.contains(where: { $0.ask?.isOpen == true }) == true
        }
        guard let question = store.savedConversation(claude.id)?.messages.first(where: { $0.ask?.isOpen == true }) else {
            throw nativeFailure("Synthetic question missing")
        }
        // Make the real pending question older than the ordinary transcript window.
        store.updateConversation(claude.id) { room in
            for index in 1...65 { room.messages.append(Message(author: "Jason", text: "Later observing note \(index)", state: "sent")) }
        }
        fixture.pump()
        let beforeClick = try fixture.snapshot()
        try captureState(fixture, named: "waiting", waitingRoom: "Claude room")
        let readings = try fixture.greenLightSamples("Claude room", in: beforeClick, count: 12, interval: 0.17)
        print("PULSE green samples \(readings.map { String(format: "%.2f", $0) }.joined(separator: ", "))")
        let pulsing = (readings.max() ?? 0) - (readings.min() ?? 0) > 0.13
        store.setReduceMotion(true)
        fixture.pump()
        let steadyFrame = try fixture.snapshot()
        let reduced = try fixture.greenLightSamples("Claude room", in: steadyFrame, count: 5, interval: 0.23)
        let steady = (reduced.max() ?? 0) - (reduced.min() ?? 0) < 0.04 && (reduced.min() ?? 0) > 0.15
        let reduceMotion = try fixture.snapshot()
        check(reduced.isEmpty && steadyFrame.circle("Claude room") < 0.08 && reduceMotion.contains("Waiting on you: Claude"), "Reduce Motion: the waiting text, and no light to pulse (Polish 1)")
        try captureState(fixture, named: "reduce-motion")
        store.setReduceMotion(false)
        fixture.pump()

        send(in: codex, text: "Begin the synthetic observing calculation.")
        try fixture.wait("Codex's reply received real progress") {
            fixture.transport(codex, "codex")?.sends == 1 && store.roomSeat("codex", in: codex.id)?.lastEventAt != nil
        }
        // Age the timestamp written by the real transport event. The sidebar's real timer
        // crosses its threshold on its own. No light, summary, seat state or activity is injected.
        store.inRoom(codex.id) {
            store.seats["codex"]?.lastEventAt = Date().addingTimeInterval(-297)
        }
        fixture.pump(0.25)
        let fresh = try fixture.snapshot()
        fixture.pump(3.2)
        var stalled = try fixture.snapshot()
        let captureDeadline = Date().addingTimeInterval(5)
        while !stalled.contains("Codex stuck 5 min"), Date() < captureDeadline {
            fixture.pump(0.2)
            stalled = try fixture.snapshot()
        }
        let freshGreen = fresh.light("Codex room", "green")
        let stalledAmber = stalled.light("Codex room", "amber")
        print("STALL fresh green=\(freshGreen), later amber=\(stalledAmber), warning=\(stalled.contains("Codex stuck 5 min"))")
        let amberCorrect = fresh.contains("Teammate is writing") && !fresh.contains("Codex stuck")
            && stalled.contains("Codex stuck 5 min") && stalled.circle("Codex room") < 0.08
        try captureState(fixture, named: "stalled", waitingRoom: "Claude room")
        let menuTitles = try readConnectionMenu(fixture, frame: fixture.snapshot())
        print("MENU \(menuTitles)")
        check(menuTitles.contains(where: { $0.contains("Connected in Collaboration") }) &&
              menuTitles.contains(where: { $0.contains("Disconnected in Eve room") }),
              "Eve's ellipsis menu shows both room connections at the same time")
        fixture.transport(codex, "eve")?.disconnect()
        fixture.pump(0.55)
        let priority = try fixture.snapshot()
        let codexStillStalled = store.roomSeat("codex", in: codex.id).map {
            $0.active && Date().timeIntervalSince($0.lastEventAt ?? Date()) >= 300
        } == true
        let priorityRed = priority.light("Codex room", "red")
        print("PRIORITY red=\(priorityRed), Codex still stalled=\(codexStillStalled)")
        // focused-update-1: whole-room status only. Codex is still here (and stalled), so Eve
        // dropping out of the Codex room shows on her chip, not as a per-person red row.
        let priorityAmber = priority.light("Codex room", "amber")
        print("PRIORITY amber=\(priorityAmber) amberCorrect=\(amberCorrect) stuck=\(priority.contains("Codex stuck")) evePerPerson=\(priority.contains("Eve disconnected here")) nobody=\(priority.contains("Nobody connected here"))")
        check(amberCorrect && codexStillStalled && !priority.contains("Eve disconnected here") &&
              priority.circle("Codex room") < 0.08 && priority.contains("Codex stuck"),
              "real reply stalls at five minutes; one member dropping out keeps the whole-room status (stalled), not a per-person red")

        let selectedBefore = store.conversation.id
        do { try fixture.clickRoom("Claude room") }
        catch { print("FIXTURE sidebar click unavailable: \(error.localizedDescription)") }
        fixture.pump(0.65)
        let clickSelectedRoom = store.conversation.id == claude.id
        if !clickSelectedRoom { print("FIXTURE click did not select Claude; using store selection to continue baseline evidence"); _ = store.selectConversation(claude.id); fixture.pump(0.5) }
        let ui = RoomUIBook.mounted?.ui(claude.id)
        let selected = try fixture.snapshot()
        let questionVisible = ui.flatMap { room in
            room.rowFrames.frames[question.id].map { $0.maxY > 0 && $0.minY < room.rowFrames.viewport }
        } == true
        let jump = ui?.questionNav.target == question.id && ui?.questionReach == question.id && questionVisible
        let kept = store.savedConversation(claude.id)?.messages.first(where: { $0.id == question.id })?.ask?.isOpen == true
        store.answerAsk(question.id, with: "Ship it")
        try fixture.wait("Claude received Jason's answer") {
            store.savedConversation(claude.id)?.messages.first(where: { $0.id == question.id })?.ask?.answer == "Ship it"
        }
        let answered = try fixture.snapshot()
        check(clickSelectedRoom && selectedBefore == collab.id && beforeClick.contains("Waiting on you: Claude") && readings.isEmpty && beforeClick.circle("Claude room") < 0.08 && jump && kept &&
              selected.contains("Waiting on you: Claude") && !answered.contains("Waiting on you: Claude"),
              "unselected question says Waiting on you (no pulsing light, Polish 1), row click scrolls to the old question, and only answer delivery clears it")
        fixture.transport(claude, "claude")?.eventHandler?(.finished(status: "completed", message: nil))
        fixture.pump(0.35)
        send(in: claude, text: "One more synthetic decision.")
        try fixture.wait("Claude's next turn starts") { (fixture.transport(claude, "claude")?.sends ?? 0) >= 3 }
        fixture.transport(claude, "claude")?.question("Dismiss this observing question?")
        try fixture.wait("second question is open") { store.conversation.messages.last?.ask?.isOpen == true }
        let beforeDismiss = try fixture.snapshot()
        if let last = store.conversation.messages.last { store.dismissAsk(last.id) }
        fixture.pump(0.35)
        let dismissed = try fixture.snapshot()
        let settledGreen = dismissed.light("Claude room", "green")
        fixture.pump(0.55)
        let later = try fixture.snapshot()
        check(beforeDismiss.contains("Waiting on you: Claude") && !dismissed.contains("Waiting on you: Claude") &&
              dismissed.contains("Unread reply") && store.sidebarRoomActivity(store.conversation).steady.light == .unread && later.contains("Unread reply"),
              "dismissing the last pending question keeps its distinct resting unread mark")
        try captureState(fixture, named: "replies-ready")

        store.setDraft("A synthetic observing note.", for: fixture.reference.id)
        fixture.pump(0.6)
        let draft = try fixture.snapshot()
        try captureState(fixture, named: "draft")
        store.persistenceWriter = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        store.setDraft("An unsaved synthetic draft.", for: fixture.reference.id)
        try fixture.wait("the real writer rejects the offscreen draft checkpoint") { store.storageError != nil }
        let failedSave = try fixture.snapshot()
        check(draft.contains("Draft") && failedSave.contains("Couldn't save") && failedSave.circle("Reference") < 0.08 &&
              !ready.contains("Saved on this Mac"), "failed save labels the affected room and a normal room has no second line")
        try captureState(fixture, named: "couldnt-save")
        print("Room lights regression checks finished with \(failures) failure(s)")
        if failures > 0 { exit(1) }
    }

    @MainActor private static func captureState(_ fixture: RoomLightsFixture, named name: String, waitingRoom: String? = nil) throws {
        guard fixture.shots != nil else { return }
        for color: ColorScheme in [.dark, .light] {
            fixture.applyTheme(color)
            let appearance = color == .dark ? "dark" : "light"
            var frame = try fixture.snapshot()
            if let waitingRoom {
                let position = frame.box(waitingRoom)
                for _ in 0..<12 where frame.light(waitingRoom, box: position, "green") < 0.16 {
                    fixture.pump(0.13)
                    frame = try fixture.snapshot(readText: false)
                }
            }
            try fixture.save(frame, name + "-" + appearance)
        }
        fixture.applyTheme(.dark)
    }

    @MainActor private static func readConnectionMenu(_ fixture: RoomLightsFixture, frame: RoomLightsSnapshot) throws -> [String] {
        guard let eve = frame.box("Eve") else { return [] }
        // The old sidebar uses a synchronous system menu that blocks this offscreen process
        // in AppKit's tracking loop. Its menu builder offers only actions for the selected room.
        guard FileManager.default.fileExists(atPath: "Sources/Silkwire/SidebarRoomStatus.swift") else {
            print("MENU baseline has only the selected-room native menu")
            return []
        }

        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        try fixture.click(x: frame.sidebarWidth - 35, yFromTop: eve.midY)
        fixture.pump(0.45)
        let windows = NSApp.windows.filter { !existing.contains(ObjectIdentifier($0)) }
        print("MENU windows \(windows.map { String(describing: type(of: $0)) })")
        for window in windows {
            guard let content = window.contentView, content.bounds.width > 100,
                  let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { continue }
            content.layoutSubtreeIfNeeded()
            content.cacheDisplay(in: content.bounds, to: bitmap)
            guard let menu = bitmap.cgImage else { continue }
            let labels = try RoomLightsSnapshot.read(menu).map(\.0)
            guard labels.contains(where: { $0.localizedCaseInsensitiveContains("Room connections") }) else { continue }

            if let shots = fixture.shots, let app = frame.image.cgImage {
                let width = min(app.width, Int(frame.sidebarWidth * frame.scale) + menu.width + 12)
                let height = app.height
                if let crop = app.cropping(to: CGRect(x: 0, y: 0, width: width, height: height)),
                   let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    canvas.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
                    // Offscreen protection parks both native windows at the same origin.
                    // Put the captured popover back by its sidebar anchor.
                    let x = Int((frame.sidebarWidth - 23) * frame.scale)
                    let y = height - Int(eve.midY * frame.scale) - menu.height / 2
                    let menuRect = CGRect(x: x, y: y, width: menu.width, height: menu.height)
                    let backdrop = CGPath(roundedRect: menuRect.insetBy(dx: 6, dy: 4), cornerWidth: 19, cornerHeight: 19, transform: nil)
                    // AppKit's translucent material is transparent in an offscreen view capture.
                    canvas.addPath(backdrop)
                    canvas.setFillColor(CGColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 1))
                    canvas.setStrokeColor(CGColor(red: 0.3, green: 0.29, blue: 0.33, alpha: 1))
                    canvas.setLineWidth(2)
                    canvas.drawPath(using: .fillStroke)
                    canvas.draw(menu, in: menuRect)
                    if let image = canvas.makeImage(), let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                        try data.write(to: shots.appendingPathComponent("mixed-menu-dark.png"), options: .atomic)
                    }
                }
            }
            try fixture.click(x: 30, yFromTop: eve.midY)
            return labels
        }
        return []
    }
}
