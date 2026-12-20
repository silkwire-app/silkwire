import SwiftUI
import Foundation
import AppKit
import Darwin

/// Only a separately copied candidate in a marked private session can enter this mode.
/// No provider runtime, owner library, clipboard or global input event is used.
enum AgentTestSession {
    static func validate(library: URL) throws {
        // standardizedFileURL rewrites /private/tmp to the /tmp alias on macOS.
        // Keep the real path selected by mkdtemp and compare canonical paths.
        let root = library.deletingLastPathComponent()
        guard root.path.hasPrefix("/private/tmp/Silkwire-AgentTest-") || BuildTrip.allows(root: root.path),
              try NativeTemporaryDirectory.canonical(root).path == root.path,
              let attributes = try? FileManager.default.attributesOfItem(atPath: root.path),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let marker = try JSONSerialization.jsonObject(with: NativeScopedRoot(root).readData("session.json", limit: 65536)) as? [String: Any],
              let session = marker["session"] as? String, UUID(uuidString: session) != nil,
              try NativeTemporaryDirectory.canonical(Bundle.main.bundleURL).path == root.appendingPathComponent("Silkwire Agent Test.app").path,
              marker["testExecutableSHA256"] as? String == (try StagingInstaller.sha(Data(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/Silkwire")))),
              Bundle.main.object(forInfoDictionaryKey: "SilkwireAgentTestSession") as? String == session,
              Bundle.main.bundleIdentifier == marker["testBundleID"] as? String,
              Bundle.main.bundleIdentifier?.hasPrefix("app.silkwire.agent-test.") == true,
              marker["revision"] as? String == Bundle.main.object(forInfoDictionaryKey: "SilkwireGitRevision") as? String,
              marker["simulatedTeammates"] as? Bool == true else {
            throw nativeFailure("Private agent test configuration is missing or invalid. Owner data was not opened.")
        }
        var info = stat()
        if lstat(library.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR,
                  try NativeTemporaryDirectory.canonical(library).path == root.path + "/Library" else { throw nativeFailure("Private test library must be a real directory in this session.") }
        }
    }
    @MainActor private static var controller: AgentTestController?
    @MainActor static func start(store: ConversationStore) async {
        guard store.environment.agentTest, store.storageError == nil else { return }
        if store.conversations.count == 1, store.conversation.messages.isEmpty {
            store.renameConversation("Test Room One")
            store.conversation.messages = (0..<45).map { Message(author: "Codex", text: "Synthetic scroll fixture \($0)\n\nThis conversation belongs only to the private candidate.", state: "completed") }
            _ = store.save()
            _ = store.newConversation(title: "Test Room Two", reconnect: false)
        }
        store.connect()
        controller = AgentTestController(store: store)
    }
}

@MainActor final class AgentTestTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    private(set) var identity: ProviderIdentity?
    let agent: String, roomID: String
    private var closed = false, connected = false
    private var stream: Task<Void, Never>?
    private var sends: [[String: Any]] = []
    private var stops = 0
    private static var all: [AgentTestTransport] = []
    private static var held: [AgentTestTransport] = []
    init(agent: String, roomID: String) { self.agent = agent; self.roomID = roomID; Self.all.append(self) }
    /// How long each synthetic teammate takes to connect, in milliseconds (Rooms round: live
    /// rooms take a few seconds, and clicks land while they do). Zero by default.
    static var connectDelayMs: [String: Int] = [:]
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        if let delay = Self.connectDelayMs[agent] ?? Self.connectDelayMs["*"], delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
        let value = saved ?? ProviderIdentity(id: "synthetic-agent-test-" + agent + "-" + UUID().uuidString, started: false)
        identity = value; connected = true; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sends.append(["requestID": requestID, "prompt": text, "attachments": attachments.map(\.name)])
        let current = text.range(of: NativeRoom.currentRequestHeader, options: .backwards).map { String(text[$0.upperBound...]) } ?? text
        if current.contains("synthetic all-pass proof") || current.contains("synthetic handoff proof") {
            let words = current.contains("synthetic all-pass proof") ? "PASS" :
                (agent == "claude" ? "@Codex, please comment on this proposal." : "The proposal is ready.")
            eventHandler?(.delta(words))
            eventHandler?(.finished(status: "completed", message: nil))
            return
        }
        if current.contains("synthetic failure proof"), agent == "codex" {
            eventHandler?(.finished(status: "failed", message: "Synthetic connection failure"))
            return
        }
        let phrase = ["ORCHID-ALPHA-731", "COBALT-BETA-942"].first { current.contains($0) } ?? "synthetic fixture"
        eventHandler?(.delta("Simulated \(names[agent] ?? agent): received " + phrase + "."))
        if current.localizedCaseInsensitiveContains("hold this reply") {
            Self.held.append(self)
            if agent == "claude" && current.contains("synthetic first question") {
                eventHandler?(.delta(" @Codex, please comment."))
            }
            stream = Task { [weak self] in
                var count = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, let self, !self.closed else { return }
                    count += 1; self.eventHandler?(.delta(" chunk-\(count)"))
                }
            }
            return
        }
        // "stream a long reply" streams a long, many-paragraph reply word by word (about 25 ms
        // a word), the way a real teammate's long answer arrives. Synthetic words only.
        if current.localizedCaseInsensitiveContains("stream a long reply") {
            stream?.cancel()
            stream = Task { @MainActor [weak self] in
                for word in 0..<Self.streamWords {
                    try? await Task.sleep(for: .milliseconds(25))
                    guard !Task.isCancelled, let self else { return }
                    let paragraph = word > 0 && word % 55 == 0 ? "\n\n" : " "
                    self.eventHandler?(.delta(paragraph + "word\(word)"))
                }
                guard !Task.isCancelled else { return }
                self?.eventHandler?(.finished(status: "completed", message: nil))
            }
            return
        }
        eventHandler?(.finished(status: "completed", message: nil))
    }
    private func finish(status: String, text: String) {
        stream?.cancel(); stream = nil
        Self.held.removeAll { $0 === self }
        eventHandler?(.delta(text)); eventHandler?(.finished(status: status, message: status == "failed" ? "Synthetic failure on demand" : nil))
    }
    static func demoEvent(room: String, operation: String, text: String) {
        for transport in held where transport.roomID == room {
            if operation == "stream" { transport.eventHandler?(.delta(text)) }
            else { transport.finish(status: operation == "fail" ? "failed" : "completed", text: text) }
        }
    }
    static func evidence() -> [[String: Any]] {
        all.map { ["room": $0.roomID, "agent": $0.agent, "identity": $0.identity?.id ?? "", "live": $0.connected && !$0.closed, "sends": $0.sends, "stops": $0.stops] }
    }
    /// How many synthetic words a streamed long reply has (about 25 seconds).
    static let streamWords = 1000
    static func releaseHeld() -> Int {
        let waiting = held
        for transport in waiting { transport.finish(status: "completed", text: " Released.") }
        return waiting.count
    }
    func stop() async throws { stops += 1; finish(status: "interrupted", text: "") }
    func stopPrevious() async throws {}
    func close() { closed = true; stream?.cancel(); stream = nil; Self.held.removeAll { $0 === self } }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Simulated teammate; no sign-in inspection.") }
}

/// Local request/response transport for test drivers. Commands are restricted to
/// this app's windows. It deliberately cannot execute shell or control other apps.
@MainActor final class AgentTestController {
    let store: ConversationStore
    let root: URL
    private var listener: Task<Void, Never>?
    private var accepted = Set<String>()
    private var lastScroll: [String: Double] = [:]
    private let instance = UUID().uuidString
    /// The private `arrive` action's run and its progress.
    private var arrivals: Task<Void, Never>?
    private var arrivalReport: [String: Any] = ["arrived": 0, "streamed": 0, "done": true]
    private func startArrivals(count: Int, every: Int, words: Int, paragraphs: Int) {
        arrivals?.cancel()
        let room = store.conversation.id, author = names["claude"] ?? "Claude"
        arrivalReport = ["arrived": 0, "streamed": 0, "done": false, "room": room.uuidString, "author": author]
        arrivals = Task { @MainActor [weak self] in
            var last: UUID?
            for index in 0..<count {
                if every > 0 { try? await Task.sleep(for: .milliseconds(every)) } else { await Task.yield() }
                guard !Task.isCancelled, let self else { return }
                let text = (0..<paragraphs).map { "Arrival \(index), paragraph \($0): a synthetic finished reply, long enough to take real work to draw and to parse for display." }.joined(separator: "\n\n")
                let message = Message(author: author, text: text, state: words > 0 && index == count - 1 ? "streaming" : "completed")
                last = message.id
                self.store.updateConversation(room) { $0.messages.append(message) }
                self.arrivalReport["arrived"] = index + 1; self.arrivalReport["lastID"] = message.id.uuidString
            }
            guard words > 0, let last else { self?.arrivalReport["done"] = true; return }
            for word in 0..<words {
                try? await Task.sleep(for: .milliseconds(25))
                guard !Task.isCancelled, let self else { return }
                self.store.updateConversation(room) { room in
                    if let i = room.messages.lastIndex(where: { $0.id == last }) { room.messages[i].text += (word % 55 == 54 ? "\n\n" : " ") + "word\(word)" }
                }
                self.arrivalReport["streamed"] = word + 1
            }
            guard let self else { return }
            self.store.updateConversation(room) { room in if let i = room.messages.lastIndex(where: { $0.id == last }) { room.messages[i].state = "completed" } }
            self.arrivalReport["done"] = true
        }
    }
    /// The private copy runs behind other windows, where macOS would otherwise slow its
    /// timers and drawing (App Nap) and the driver would wait many seconds for an answer.
    private let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Private agent test: answer the driver promptly in the background")
    init(store: ConversationStore) {
        self.store = store; root = store.directory.deletingLastPathComponent()
        try? JSONSerialization.data(withJSONObject: ["instance": instance, "pid": getpid()]).write(to: root.appendingPathComponent("controller.json"), options: .atomic)
        listener = Task { [weak self] in
            while !Task.isCancelled {
                self?.poll()
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
    }
    private func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap { views($0) } }
    private var window: NSWindow? { NSApp.windows.first { item in
        item.isVisible && item.title.contains("Silkwire") && item.contentView.map { views($0).contains { $0 is AttachmentTextView } } == true
    } }
    private var transcripts: [NSScrollView] {
        guard let content = window?.contentView else { return [] }
        return views(content).compactMap { $0 as? NSScrollView }.filter {
            !$0.isHiddenOrHasHiddenAncestor && !($0.documentView is NSTextView) && ($0.documentView?.bounds.height ?? 0) > $0.contentSize.height
        }
    }
    /// Same top-left global screen-point convention as COMPUTER, scoped to our view.
    private func screenRect(_ view: NSView?) -> [Double] {
        guard let view, let window = view.window else { return [] }
        let rect = window.convertToScreen(view.convert(view.bounds, to: nil))
        let top = NSScreen.screens.first?.frame.maxY ?? window.frame.maxY
        return [rect.minX, top - rect.maxY, rect.width, rect.height].map(Double.init)
    }
    private var composer: AttachmentTextView? {
        guard let content = window?.contentView else { return nil }
        return views(content).compactMap { $0 as? AttachmentTextView }.first {
            $0.isEditable && !$0.isHidden && $0.identifier?.rawValue == "silkwire-composer-" + store.conversation.id.uuidString
        }
    }
    private var composers: [AttachmentTextView] { (window?.contentView.map { views($0) } ?? []).compactMap { $0 as? AttachmentTextView } }
    /// True when the caret's line lies inside the part of the writing space that nothing covers.
    private func caretClear(_ field: AttachmentTextView) -> Bool {
        guard let scroll = field.enclosingScrollView, let layout = field.layoutManager, let container = field.textContainer else { return false }
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: field.selectedRange().location, length: 0), actualCharacterRange: nil)
        var line = layout.boundingRect(forGlyphRange: glyphs, in: container)
        if line.height == 0 { line = layout.extraLineFragmentRect.height > 0 ? layout.extraLineFragmentRect : NSRect(x: 0, y: 0, width: 1, height: 17) }
        line.origin.y += field.textContainerInset.height
        var visible = scroll.documentVisibleRect
        visible.size.height -= scroll.contentInsets.bottom
        return line.minY >= visible.minY - 1 && line.maxY <= visible.maxY + 1
    }
    private static func pictureState(_ store: ConversationStore) -> [String: Any] {
        let rooms = store.conversations.map { $0.id == store.conversation.id ? store.conversation : $0 }
        let all = rooms.flatMap { $0.draftAttachments + ($0.queuedAttachments ?? []) + $0.messages.flatMap { $0.attachments ?? [] } }
        let loader = PictureLoader.shared, stats = loader.stats
        return ["attachments": all.count, "stored": all.filter(\.isStored).count, "inlineBytes": all.filter { !$0.isStored }.reduce(0) { $0 + $1.byteCount },
                "cacheBytes": loader.usedBytes, "cacheBudget": loader.budget, "cached": loader.cachedCount, "decodes": stats.decodes, "hits": stats.hits,
                "evictions": stats.evictions, "peakConcurrent": stats.peakConcurrent, "cancelled": stats.cancelled, "failures": stats.failures]
    }
    private func state() -> [String: Any] {
        ["pid": getpid(), "library": store.directory.path, "simulatedTeammates": true, "busy": store.busy, "connecting": store.connecting,
         "messages": store.conversation.messages.map { ["author": $0.author, "state": $0.state, "detail": $0.detail ?? "", "text": $0.text] },
         "activeRoom": store.conversation.id.uuidString, "draft": store.conversation.draft,
         "rooms": store.conversations.map { ["id": $0.id.uuidString, "title": $0.title] },
         "identities": store.conversation.identities.mapValues { $0.id }, "storageError": store.storageError ?? "",
         "nativeDraft": composer?.string ?? "", "composerFocused": composer.map { window?.firstResponder === $0 } ?? false, "lastScroll": lastScroll,
         "bundleID": Bundle.main.bundleIdentifier ?? "", "offscreen": AgentTestOffscreen.active, "liveComputerControl": store.computer != nil,
         // pictures-lazy-1: how pictures are held and what the thumbnail cache is doing.
         "pictures": Self.pictureState(store),
         "windowFrame": screenRect(window?.contentView), "composerFrame": screenRect(composer),
         "transcriptFrame": screenRect(transcripts.max { $0.frame.height < $1.frame.height }),
         // Each open room's view state and scroll, so a test can see what survives.
         "columns": Dictionary(uniqueKeysWithValues: (RoomUIBook.mounted?.snapshot() ?? [:]).map { ($0.key.uuidString, $0.value) }),
         "transcripts": transcripts.map { ["frame": screenRect($0), "offset": Double($0.contentView.bounds.origin.y), "documentHeight": Double($0.documentView?.bounds.height ?? 0)] as [String: Any] },
         "firstResponder": window?.firstResponder.map { String(describing: type(of: $0)) } ?? "",
         "firstResponderFrame": screenRect(window?.firstResponder as? NSView),
         // Which room's writing space holds the keyboard, and every room's draft as saved and
         // as shown in its mounted writing space, so a test can see where typing went.
         "focusedRoom": ComposerFocus.focusedRoom(in: window)?.uuidString ?? "",
         "drafts": Dictionary(uniqueKeysWithValues: store.conversations.map { ($0.id.uuidString, $0.draft) }),
         "nativeDrafts": Dictionary((window?.contentView.map { views($0) } ?? []).compactMap { $0 as? AttachmentTextView }.compactMap { field in ComposerFocus.room(of: field).map { ($0.uuidString, field.string) } }, uniquingKeysWith: { first, _ in first }),
         "composerFrames": Dictionary((window?.contentView.map { views($0) } ?? []).compactMap { $0 as? AttachmentTextView }.compactMap { field in ComposerFocus.room(of: field).map { ($0.uuidString, screenRect(field.enclosingScrollView)) } }, uniquingKeysWith: { first, _ in first }),
         // Each mounted writing space: the room kept clear at its bottom (the capacity notice
         // lies over it) and whether the caret is in view above that.
         "composerInsets": Dictionary(composers.compactMap { field in ComposerFocus.room(of: field).map { ($0.uuidString, Double(field.enclosingScrollView?.contentInsets.bottom ?? 0)) } }, uniquingKeysWith: { first, _ in first }),
         "caretClear": Dictionary(composers.compactMap { field in ComposerFocus.room(of: field).map { ($0.uuidString, caretClear(field)) } }, uniquingKeysWith: { first, _ in first }),
         "composerHeight": SilkwireDefaults.store.object(forKey: "composer.fieldHeight") as? Double ?? Double(SiloLayout.defaultComposerHeight),
         "composerHeightLimits": [Double(SiloLayout.clampedComposer(0)), Double(SiloLayout.clampedComposer(100_000))],
         "paneRooms": store.paneRooms.map(\.uuidString), "capacityNotice": store.roomCapacityNotice ?? "",
         "roomDemo": AgentTestRoomDemo.snapshot(store), "transports": AgentTestTransport.evidence(),
         "workingRoomLimit": store.workingRoomLimit, "jobDeskEnabled": store.jobDesk != nil,
         "sidebarConnection": Dictionary(uniqueKeysWithValues: agents.map { ($0, store.sidebarConnection(of: $0, in: store.conversation.id).label) }),
         "openRoom": store.conversation.id.uuidString, "sidebarRows": sidebarRowFrames(),
         // The rows drawn highlighted, each room still connecting, and each row's words.
         "highlightedRows": AgentTestSidebarRows.views.keyEnumerator().compactMap { $0 as? NSUUID }.filter { (AgentTestSidebarRows.views.object(forKey: $0) as? AgentTestRowProbe.Probe)?.highlighted == true && AgentTestSidebarRows.views.object(forKey: $0)?.window === window }.map { ($0 as UUID).uuidString },
         "connectingRooms": store.conversations.filter { $0.id == store.conversation.id ? store.connecting : store.columnState($0.id)?.connecting == true }.map(\.id.uuidString),
         "rowStatus": Dictionary(uniqueKeysWithValues: store.conversations.map { ($0.id.uuidString, store.sidebarRoomActivity($0).status(at: Date()).detail ?? "") })]
    }
    /// Each sidebar room row's frame, in the top-left screen coordinates "computer" clicks use.
    private func sidebarRowFrames() -> [String: [Double]] {
        guard let window, let content = window.contentView else { return [:] }
        let top = NSScreen.screens.first?.frame.maxY ?? window.frame.maxY
        var found: [String: [Double]] = [:]
        // Measured on each row's own AppKit view; "visible" is false when the sidebar would clip it.
        for case let id as NSUUID in AgentTestSidebarRows.views.keyEnumerator() {
            guard let view = AgentTestSidebarRows.views.object(forKey: id), view.window === window else { continue }
            let screen = window.convertToScreen(view.convert(view.bounds, to: nil))
            let visible = view.visibleRect.height >= view.bounds.height - 1
            found[(id as UUID).uuidString] = [screen.minX, top - screen.maxY, screen.width, screen.height, visible ? 1 : 0]
        }
        if !found.isEmpty { return found }
        func value(_ object: NSObject, _ key: String) -> Any? {
            object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
        }
        func walk(_ item: Any, _ depth: Int) {
            guard depth < 60, let object = item as? NSObject else { return }
            if let id = value(object, "accessibilityIdentifier") as? String, id.hasPrefix("sidebar.room."),
               let frame = (value(object, "accessibilityFrame") as? NSValue)?.rectValue {
                found[String(id.dropFirst("sidebar.room.".count))] = [frame.minX, top - frame.maxY, frame.width, frame.height]
            }
            for child in value(object, "accessibilityChildren") as? [Any] ?? [] { walk(child, depth + 1) }
        }
        walk(window, 0)
        return found
    }
    /// A real event for this app's own queue (never the system's): local monitors and the
    /// window see it exactly as they see hardware input. Nothing leaves this process.
    private func postPrivate(_ event: NSEvent) { NSApp.postEvent(event, atStart: false) }
    private func poll() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("requests"), includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" {
            let id = file.deletingPathExtension().lastPathComponent
            guard UUID(uuidString: id) != nil, accepted.insert(id).inserted else { continue }
            var reply: [String: Any] = [:]
            do {
                let request = try JSONSerialization.jsonObject(with: NativeScopedRoot(root.appendingPathComponent("requests")).readData(file.lastPathComponent, limit: 65536)) as? [String: Any] ?? [:]
                guard request["instance"] as? String == instance else { continue }
                let result = try perform(request)
                reply = ["ok": true, "state": state(), "result": result]
            } catch { reply = ["ok": false, "error": error.localizedDescription, "state": state()] }
            try? JSONSerialization.data(withJSONObject: reply, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("responses/" + id + ".json"), options: .atomic)
        }
    }
    private func perform(_ request: [String: Any]) throws -> [String: Any] {
        guard store.environment.agentTest else { throw nativeFailure("Private tests only") }
        switch request["action"] as? String {
        case "roomDemo": return try AgentTestRoomDemo.perform(request, store: store)
        case "sameProjectRun":
            guard SameProjectVerification.requested else { throw nativeFailure("Use the private same-project scenario") }
            let fixture = SameProjectVerification.app(store.environment)
            Task { _ = await fixture.run(store) }
            return ["evidence":fixture.evidence.path]
        case "buildTrip": return try BuildTrip.perform(request, store: store)
        case "status": store.composerFlush?()
        case "roundRace":
            // Private fake-provider fixture only. Delay the real save boundary, not the routing.
            let fail = request["failure"] as? Bool == true
            var project = Project(); project.name = "Synthetic round race"; project.participants = ["claude", "codex"]
            guard store.createProject(project, conversationTitle: "Synthetic round race") else { throw nativeFailure("Cannot prepare private fake team") }
            store.persisterOverride = AgentTestRoundSaveDelay(base: JSONWorkspacePersister(target: store.directory.appendingPathComponent("workspace.json"), writer: { try $0.write(to: $1, options: .atomic) }), fail: fail)
            store.conversation.conversationRounds = 2
            store.setOpenFloor(true); store.setReadFirst(false)
            Task { [weak store] in
                guard let store else { return }
                for _ in 0..<200 {
                    if !store.connecting && ["claude", "codex"].allSatisfy({ store.seats[$0]?.state == "connected" }) { break }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                store.composerFlush = nil // synthetic sends; do not read a still-mounting field
                store.conversation.draft = "hold this reply: synthetic first question"
                store.send()
                for _ in 0..<200 {
                    if store.conversation.messages.filter({ $0.state == "streaming" }).count >= 2 { break }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                _ = AgentTestTransport.releaseHeld()
                for _ in 0..<200 {
                    if store.conversation.messages.contains(where: { $0.detail == ConversationStore.chimeInDetail && $0.state == "sending" }) {
                        // Give the persistence queue time to enter its synthetic delay.
                        try? await Task.sleep(for: .milliseconds(150))
                        if !fail { store.conversation.draft = "Newer question from Jason"; store.send() }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }

        case "switchRoom":
            guard let value = request["room"] as? String, let id = UUID(uuidString: value), store.selectConversation(id) else { throw nativeFailure("Room unavailable or busy") }
        case "focus", "paste":
            guard let window, let field = composer else { throw nativeFailure("No editable composer is mounted") }
            guard window.makeFirstResponder(field) else { throw nativeFailure("Composer did not accept focus") }
            if request["action"] as? String == "paste" {
                guard let text = request["text"] as? String, text.utf8.count <= 24000 else { throw nativeFailure("Paste needs bounded UTF-8 text") }
                field.insertText(text, replacementRange: field.selectedRange())
                store.composerFlush?()
            }
        case "scroll":
            // "column": "last" scrolls the rightmost open column (the room just switched to, when
            // another column is pinned); without it, the tallest transcript as before.
            let rightmost = request["column"] as? String == "last"
            guard let scroll = rightmost ? transcripts.max(by: { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }) : transcripts.max(by: { $0.frame.height < $1.frame.height }),
                  let document = scroll.documentView,
                  let fraction = request["fraction"] as? Double, fraction.isFinite, (0...1).contains(fraction) else { throw nativeFailure("Scrollable transcript unavailable, or invalid fraction") }
            let y = max(0, document.bounds.height - scroll.contentSize.height) * fraction
            let before = scroll.contentView.bounds.origin.y
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView)
            lastScroll = ["before": before, "after": scroll.contentView.bounds.origin.y, "documentHeight": document.bounds.height, "viewportHeight": scroll.contentSize.height]
        case "send":
            store.composerFlush?(); guard store.canSend else { throw nativeFailure("Private test room is not ready to send") }; store.send()
        case "screenshot":
            guard let content = window?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { throw nativeFailure("Window unavailable") }
            content.cacheDisplay(in: content.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]) else { throw nativeFailure("Cannot capture private window") }
            try data.write(to: root.appendingPathComponent("screenshot.png"), options: .atomic)
        case "workbench": return try AgentTestWorkbench.perform(request, store: store, window: window)
        case "pictureSeed", "pictureOpen", "picture": return try AgentTestPictureDriver.perform(request, store: store, window: window)
        case "projectSheet": return try AgentTestProjectSheet.perform(request, store: store, window: window)
        case "computer":
            guard let marker = request["marker"] as? String, let parsed = try ComputerRequest.parse(marker) else { throw nativeFailure("Supply one valid COMPUTER marker.") }
            return try performComputer(parsed)
        case "releaseHeld": return ["released": AgentTestTransport.releaseHeld()]
        case "arrive":
            // Finished replies from a local synthetic teammate arrive in the room being written in,
            // one every `everyMs`, the way replies land while Jason reads: no Send, so following
            // stays as it is. Then `streamWords` words stream into the last one, a word every 25 ms
            // (redraws where only that row changes). Synthetic words only; nothing is saved by it.
            guard let count = request["count"] as? Int, (1...3000).contains(count) else { throw nativeFailure("arrive needs a count of 1 to 3000") }
            let every = request["everyMs"] as? Int ?? 20, words = request["streamWords"] as? Int ?? 0, paragraphs = request["paragraphs"] as? Int ?? 40
            guard (0...2000).contains(every), (0...5000).contains(words), (1...400).contains(paragraphs) else { throw nativeFailure("arrive: everyMs 0-2000, streamWords 0-5000, paragraphs 1-400") }
            startArrivals(count: count, every: every, words: words, paragraphs: paragraphs)
            return arrivalReport
        case "arrivals": return arrivalReport
        case "find":
            // Find in the room being written in, as typing in its Find field does (the room's
            // Find text); an empty text closes Find. Reports the match Find lands on.
            guard let text = request["text"] as? String, text.count <= 80, let ui = RoomUIBook.mounted?.ui(store.conversation.id) else { throw nativeFailure("find needs a text of up to 80 characters") }
            ui.showFind = !text.isEmpty; ui.messageSearch = text
            return ["hits": SearchHit.find(in: store.conversation.messages, query: text).map { $0.messageID.uuidString }]
        case "blur": guard let window, window.makeFirstResponder(nil) else { throw nativeFailure("Focus could not be cleared") }
        case "revealSidebarRow":
            // Scrolls the sidebar (never anything else) so this room's row is fully on screen.
            guard let value = request["room"] as? String, let id = UUID(uuidString: value), let view = AgentTestSidebarRows.views.object(forKey: id as NSUUID) else { throw nativeFailure("Unknown sidebar row") }
            view.scrollToVisible(view.bounds)
        case "focusRoom":
            guard let window, let content = window.contentView, let value = request["room"] as? String,
                  let field = views(content).compactMap({ $0 as? AttachmentTextView }).first(where: { $0.identifier?.rawValue == "silkwire-composer-" + value }),
                  window.makeFirstResponder(field) else { throw nativeFailure("That room's composer is not mounted") }
        case "resize":
            guard let window, let width = request["width"] as? Double, let height = request["height"] as? Double, (400...3000).contains(width), (300...2000).contains(height) else { throw nativeFailure("Resize needs a sensible width and height") }
            window.setContentSize(NSSize(width: width, height: height))
        case "placeUnderPointer":
            guard !AgentTestOffscreen.active else { throw nativeFailure("This private copy stays off screen; placeUnderPointer is unavailable") }
            // Moves this private window so the given point of it (from its top-left) lies under
            // the pointer. The pointer itself is never moved. An offscreen test never comes on screen.
            guard !AgentTestOffscreen.active else { throw nativeFailure("This private copy stays off screen; placeUnderPointer is unavailable") }
            guard let window, let content = window.contentView, let x = request["x"] as? Double, let y = request["y"] as? Double,
                  content.bounds.contains(NSPoint(x: x, y: y)) else { throw nativeFailure("Name a point inside this window") }
            let mouse = NSEvent.mouseLocation
            window.setFrameOrigin(NSPoint(x: mouse.x - x, y: mouse.y - (content.bounds.height - y)))
            return ["pointerInWindow": [Double(window.mouseLocationOutsideOfEventStream.x), Double(window.mouseLocationOutsideOfEventStream.y)]]
        case "navKey":
            // Page Up (116), Home (115) or Up (126), as a real key event in this window.
            guard let window, let code = request["keyCode"] as? Int, [116, 115, 126].contains(code),
                  let event = NSEvent.keyEvent(with: .keyDown, location: window.mouseLocationOutsideOfEventStream, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code)) else { throw nativeFailure("Only Page Up, Home and Up are supported") }
            postPrivate(event)
            return ["pointer": [Double(window.mouseLocationOutsideOfEventStream.x), Double(window.mouseLocationOutsideOfEventStream.y)]]
        case "typeKeys":
            // Plain characters as real key-down events in this window: they reach whichever
            // view holds the keyboard, exactly as typing does. Nothing leaves this process.
            guard let window, let text = request["text"] as? String, !text.isEmpty, text.count <= 80,
                  text.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 32 && $0.value < 127 }) else { throw nativeFailure("typeKeys needs up to 80 plain characters") }
            for character in text {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: window.mouseLocationOutsideOfEventStream, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: String(character), charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: 0) else { throw nativeFailure("Key event unavailable") }
                postPrivate(event)
            }
        case "focusTranscript":
            // Puts the keyboard inside the transcript at a point of this window (top-left screen
            // coordinates), as keyboard navigation into a transcript does, so a scrolling key
            // really scrolls it. Reports which view took it.
            guard let window, let x = request["x"] as? Double, let y = request["y"] as? Double else { throw nativeFailure("focusTranscript needs a point") }
            let top = NSScreen.screens.first?.frame.maxY ?? window.frame.maxY
            let local = window.convertPoint(fromScreen: NSPoint(x: x, y: top - y))
            guard let scroll = transcripts.first(where: { $0.bounds.contains($0.convert(local, from: nil)) }) else { throw nativeFailure("No transcript at that point") }
            let candidates: [NSView?] = [scroll.documentView, scroll.contentView, scroll]
            guard let taken = candidates.compactMap({ $0 }).first(where: { window.makeFirstResponder($0) }) else { throw nativeFailure("Nothing in that transcript accepts the keyboard") }
            return ["took": String(describing: type(of: taken))]
        case "composerHeight":
            // The writing space's saved height, as dragging its top edge sets it (same clamp).
            guard let value = request["height"] as? Double, value.isFinite else { throw nativeFailure("composerHeight needs a height") }
            SilkwireDefaults.store.set(Double(SiloLayout.clampedComposer(CGFloat(value))), forKey: "composer.fieldHeight")
        case "wheel":
            // One upward wheel tick at a point of this window (top-left screen coordinates).
            guard let window, let x = request["x"] as? Double, let y = request["y"] as? Double,
                  let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 24, wheel2: 0, wheel3: 0) else { throw nativeFailure("Wheel needs a point") }
            // A synthesized wheel event has no window, so the queue would not route it: hand it
            // to the transcripts' observers the way their monitor does, with the point in
            // this window's coordinates.
            let top = NSScreen.screens.first?.frame.maxY ?? window.frame.maxY
            let local = window.convertPoint(fromScreen: NSPoint(x: x, y: top - y))
            // Without a window, AppKit reads the location as a flipped screen point.
            cg.location = CGPoint(x: local.x, y: top - local.y)
            guard let placed = NSEvent(cgEvent: cg) else { throw nativeFailure("Wheel event unavailable") }
            ScrollIntentObserver.Coordinator.deliverForAgentTest(placed, window: window)
            return ["locationInWindow": [Double(placed.locationInWindow.x), Double(placed.locationInWindow.y)], "wanted": [Double(local.x), Double(local.y)], "deltaY": Double(placed.scrollingDeltaY)]
        case "quit": store.shutdown(); DispatchQueue.main.async { NSApp.terminate(nil) }
        default: throw nativeFailure("Unknown private test action")
        }
        return [:]
    }
    /// Shared production parser, private backend. No CGEvent, global capture,
    /// shell, credential access, clipboard or other application can be reached.
    private func performComputer(_ request: ComputerRequest) throws -> [String: Any] {
        guard let window, let content = window.contentView else { throw nativeFailure("Private candidate window unavailable") }
        if let app = request.app {
            let allowed = [Bundle.main.bundleIdentifier ?? "", "Silkwire Agent Test"].map { $0.lowercased() }
            guard allowed.contains(app.lowercased()) else { throw nativeFailure("Private computer control cannot target another application.") }
        }
        if let title = request.window { guard window.title.localizedCaseInsensitiveContains(title) else { throw nativeFailure("That window is outside this private candidate.") } }
        var result: [String: Any] = ["action": request.action.rawValue, "backend": "private AppKit window", "scope": "private-candidate-window"]
        func point() throws -> NSPoint {
            guard let x = request.x, let y = request.y else { throw nativeFailure("This action needs private-window coordinates.") }
            let top = NSScreen.screens.first?.frame.maxY ?? window.frame.maxY
            let local = window.convertPoint(fromScreen: NSPoint(x: x, y: top - y))
            guard content.bounds.contains(content.convert(local, from: nil)) else { throw nativeFailure("The point is outside the private candidate window. No input posted.") }
            return local
        }
        switch request.action {
        case .focus:
            _ = try perform(["action": "focus"])
        case .type:
            _ = try perform(["action": "paste", "text": request.text ?? ""])
        case .click, .doubleClick, .rightClick:
            let local = try point(), right = request.action == .rightClick
            for count in 1...(request.action == .doubleClick ? 2 : 1) {
                for down in [true, false] {
                    let type: NSEvent.EventType = right ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .leftMouseDown : .leftMouseUp)
                    guard let event = NSEvent.mouseEvent(with: type, location: local, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: down ? 1 : 0) else { throw nativeFailure("Cannot create private-window input.") }
                    window.sendEvent(event)
                }
            }
        case .scroll:
            let local = try point()
            guard let scroll = transcripts.first(where: { $0.bounds.contains($0.convert(local, from: nil)) }), let document = scroll.documentView else { throw nativeFailure("Point at this candidate's scrollable transcript.") }
            let before = scroll.contentView.bounds.origin
            let after = NSPoint(x: min(max(0, before.x + CGFloat(request.dx) * 36), max(0, document.bounds.width - scroll.contentSize.width)),
                                y: min(max(0, before.y + CGFloat(request.dy) * 36), max(0, document.bounds.height - scroll.contentSize.height)))
            scroll.contentView.scroll(to: after); scroll.reflectScrolledClipView(scroll.contentView)
            lastScroll = ["before": before.y, "after": scroll.contentView.bounds.origin.y, "documentHeight": document.bounds.height, "viewportHeight": scroll.contentSize.height]
        case .key:
            guard request.keys.allSatisfy({ key in
                (key.key == "a" && key.modifiers == [.command]) ||
                ([51, 117].contains(key.keyCode) && key.modifiers.isEmpty) ||
                ([36, 76].contains(key.keyCode) && (key.modifiers.isEmpty || key.modifiers == [.command]))
            }) else { throw nativeFailure("Private keys support select-all, delete and Return. Clipboard/global shortcuts are unavailable.") }
            _ = try perform(["action": "focus"])
            guard let field = composer else { throw nativeFailure("Composer unavailable") }
            for key in request.keys {
                if key.key == "a", key.modifiers.count == 1, key.modifiers.contains(.command) { field.selectAll(nil) }
                else if key.modifiers.isEmpty, key.keyCode == 51 { field.deleteBackward(nil) }
                else if key.modifiers.isEmpty, key.keyCode == 117 { field.deleteForward(nil) }
                else if [36, 76].contains(key.keyCode), key.modifiers.count == 1, key.modifiers.contains(.command) {
                    store.composerFlush?(); guard store.canSend else { throw nativeFailure("Synthetic room is not ready to send") }; store.send()
                } else if [36, 76].contains(key.keyCode), key.modifiers.isEmpty { field.insertNewline(nil) }
                else { throw nativeFailure("Private keys support select-all, delete and Return. Clipboard/global shortcuts are unavailable.") }
            }
            store.composerFlush?()
        case .screenshot:
            _ = try perform(["action": "screenshot"])
            result["screenshot"] = root.appendingPathComponent("screenshot.png").path
            result["frame"] = screenRect(content)
            result["imagePixelsPerPoint"] = window.backingScaleFactor
        case .tree:
            result["window"] = window.title; result["frame"] = screenRect(content)
            result["composerFrame"] = screenRect(composer)
            result["rooms"] = store.conversations.map { ["id": $0.id.uuidString, "title": $0.title] }
        default:
            throw nativeFailure("Private COMPUTER requests operate only this window. Shell, files, app launching and global controls are unavailable.")
        }
        return result
    }
}

/// Private agent-test save latency/failure; never selected by ordinary app sessions.
private final class AgentTestRoundSaveDelay: WorkspacePersister, @unchecked Sendable {
    let base: WorkspacePersister
    let fail: Bool
    var delayed = false
    init(base: WorkspacePersister, fail: Bool) { self.base = base; self.fail = fail }
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws {
        if !delayed && workspace.conversations.contains(where: { $0.messages.contains(where: { $0.detail == "Chime-in" && $0.state == "sending" }) }) {
            delayed = true
            Thread.sleep(forTimeInterval: 1)

        }
        if fail && delayed { throw nativeFailure("Synthetic dispatch save failure") }
        try base.persist(workspace, revision: revision)
    }
}

/// Private agent-test app only: each sidebar room row carries a tiny AppKit view, so a test can
/// find exactly where the row is drawn (and scroll it into view) and click it once.
@MainActor enum AgentTestSidebarRows { static let views = NSMapTable<NSUUID, NSView>.strongToWeakObjects() }
struct AgentTestRowProbe: NSViewRepresentable {
    let room: UUID
    /// Whether the row is drawn highlighted (the sidebar's own highlight, as Jason sees it).
    var highlighted = false
    /// Never part of hit-testing: clicks go to the row exactly as they would without it.
    final class Probe: NSView { var highlighted = false; override func hitTest(_ point: NSPoint) -> NSView? { nil } }
    func makeNSView(context: Context) -> NSView { let view = Probe(); view.highlighted = highlighted; AgentTestSidebarRows.views.setObject(view, forKey: room as NSUUID); return view }
    func updateNSView(_ view: NSView, context: Context) { (view as? Probe)?.highlighted = highlighted; AgentTestSidebarRows.views.setObject(view, forKey: room as NSUUID) }
}
