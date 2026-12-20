import AppKit
import SwiftUI
import Combine
import Foundation

// Typing stays smooth in long rooms (typing-smooth, Nov 23). The real window (ConversationView)
// hosted offscreen with a synthetic library: room A, a long room (300 messages, Builder receipts
// among them) where Jason types, and room B, Codex's one-on-one, whose long reply streams and
// finishes while he types. No provider is contacted; the transport is local and test-driven.
//
//   1. Parse cache: a Builder receipt is parsed once while its text is unchanged, and again
//      when it changes; the transcript's "is this machinery?" question uses that cache.
//   2. Typing doesn't rebuild the transcript: keys typed into room A's writing space, and the
//      draft commit that follows, leave room A's transcript as drawn (no redraw, no re-parse).
//   3. A background reply doesn't redraw the front room: words of B's reply, beside A and behind
//      it, and B finishing, never redraw A's transcript; B's own column does redraw. Each word
//      is only buffered (no store-wide change per word); the flush draws it.
//   4. The draft survives a room switch and a relaunch: switching to B and back keeps A's draft,
//      the caret comes back at its end (the next key lands after what was written), and the
//      saved library holds it.
// Also: nothing is hidden or lost (every message of both rooms is still there afterwards).

@MainActor private final class SmoothTransport: NativeAgentTransport {
    static var live: [String: SmoothTransport] = [:]
    let agent: String
    init(agent: String) { self.agent = agent }
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-typing-smooth-" + agent + "-" + UUID().uuidString)
        identity = value; return value
    }
    /// The reply starts and stays open; the test streams its words and finishes it.
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.live[agent] = self
        eventHandler?(.delta("Synthetic streaming reply."))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

private final class SmoothWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct TypingSmoothTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        var failures = 0, passes = 0
        func check(_ ok: Bool, _ name: String) {
            if ok { passes += 1; print("PASS " + name) } else { failures += 1; print("FAIL " + name) }
        }

        // 1. Parse cache (no window).
        do {
            let receipt = "## Staging work · Eve · review\nTask: Verify synthetic change\nBranch: example/change\n\n### Check · Build\nCommand: swift Scripts/build.swift --staging\nEvidence: synthetic fixture\nStatus: passed · exit 0"
            var builder = Message(author: "Builder", text: receipt, state: "completed")
            let before = BuilderSummary.cacheParses
            let first = BehindTheScenes.hides(builder), second = BehindTheScenes.hides(builder)
            _ = BuilderReceiptLine.text(builder)
            check(first == second && BuilderSummary.cacheParses == before + 1, "a Builder receipt is parsed once while its text is unchanged (hides twice, its line once: one parse)")
            check(BuilderSummary.cached(builder) == BuilderSummary.parse(builder.text), "the kept reading is the same as parsing it now")
            builder.text += "\n\n### Check · Rooms\nCommand: swift Scripts/test.swift RoomTests\nEvidence: synthetic fixture\nStatus: failed · exit 1"
            let changed = BuilderSummary.cached(builder)
            check(BuilderSummary.cacheParses == before + 2 && changed.failed == 1 && changed == BuilderSummary.parse(builder.text), "a receipt whose text changed is parsed again (a running build's receipt grows)")
            check(BehindTheScenes.hides(builder) == false, "the changed receipt's answer follows its new text (a failed check stays visible)")
        }

        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("TypingSmooth-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var long = Conversation(); long.projectID = project.id; long.title = "Long typing room"; long.roomMembers = ["claude", "codex"]
        let authors = ["Jason", "Claude", "Codex", "Eve"]
        for index in 0..<300 {
            let created = Date(timeIntervalSinceNow: Double(index - 400) * 60)
            if index % 5 == 4 {
                long.messages.append(Message(author: "Builder", text: "## Staging work · Eve · review\nTask: Verify synthetic change \(index)\nBranch: example/change-\(index)\n\n### Check · Build\nCommand: swift Scripts/build.swift --staging\nEvidence: synthetic fixture\nStatus: passed · exit 0",
                                             state: "completed", requestId: UUID().uuidString, createdAt: created))
            } else {
                let author = authors[index % 4]
                long.messages.append(Message(author: author, text: "Message \(index) in the long room. **Bold words**, `code` and a [link](https://example.com/\(index)) for the Markdown reader.\n\n- one point\n- another point",
                                             state: author == "Jason" ? "sent" : "completed", createdAt: created))
            }
        }
        var other = Conversation(); other.projectID = project.id; other.title = "Codex · one on one"
        other.focusedAgent = "codex"; other.recipient = "codex"; other.roomMembers = ["codex"]
        for index in 0..<40 { other.messages.append(Message(author: index % 2 == 0 ? "Jason" : "Codex", text: "Earlier message \(index) with Codex.", state: index % 2 == 0 ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(index - 900) * 60))) }
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = true; preferences.grok.created = false
        var workspace = ConversationWorkspace(activeID: other.id, conversations: [long, other], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let original = [long.id: long.messages.map { [$0.id.uuidString, $0.author, $0.text, $0.state] }, other.id: other.messages.map { [$0.id.uuidString, $0.author, $0.text, $0.state] }]
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in SmoothTransport(agent: agent) }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        let defaults = SilkwireDefaults.store
        let keys = ["silo.deck.v1", "room.width.v1", ThemeChoice.storageKey, BehindTheScenes.key]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set(SiloNavigator.encode(.init(openIDs: [long.id, other.id], focusedID: long.id)), forKey: "silo.deck.v1")
        defaults.set(600.0, forKey: "room.width.v1")
        defaults.set(false, forKey: BehindTheScenes.key)
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is SmoothWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func wait(_ what: String, _ seconds: Double = 8, _ done: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if done() { return true }; pump(0.05) }
            print("  (waited for " + what + ")"); return done()
        }

        // Start Codex's long reply in room B, then open room A (B keeps replying, shown beside it).
        if store.openRoomState.needsConnection { store.connect() }
        check(wait("Codex connected in room B") { !store.connecting && !store.openRoomState.needsConnection }, "room B's teammate connects (synthetic transport)")
        store.conversation.draft = "Please stream a long reply."
        check(wait("room B can send") { store.openRoomState.canSend }, "room B can send")
        store.send()
        check(wait("the reply starts") { SmoothTransport.live["codex"] != nil && store.conversation.messages.last?.state == "streaming" }, "Codex's reply in room B is streaming")
        let replyID = store.conversation.messages.last?.id
        check(store.selectConversation(long.id), "room A opens while room B keeps replying (the Staging setting)")

        let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
        host.frame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let window = SmoothWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.orderFront(nil) // parked off every screen by AgentTestOffscreen
        pump(1.2)
        check(!NSApplication.shared.isActive && (window.frame.maxX < 0 || window.frame.maxY < 0), "the test window stays off every screen")
        if !store.paneRooms.contains(other.id) { store.showPanes([other.id]); pump(0.6) }
        check(store.conversation.id == long.id && store.paneRooms.contains(other.id), "room B is shown beside room A, still replying")
        check(TranscriptDraws.count(long.id) > 0 && TranscriptDraws.count(other.id) > 0, "both rooms' transcripts are drawn")

        // 3a. Words of B's reply, beside A: only buffered per word, drawn by the flush, never in A.
        var changes = 0
        let watch = store.objectWillChange.sink { _ in changes += 1 }
        let drawnA = TranscriptDraws.count(long.id), drawnB = TranscriptDraws.count(other.id)
        guard let codex = SmoothTransport.live["codex"] else { throw nativeFailure("no live reply") }
        for word in 0..<40 { codex.eventHandler?(.delta(" word\(word)")) }
        check(changes == 0, "40 words of a reply beside the open room change nothing store-wide as they arrive (they are buffered), measured \(changes)")
        check(wait("the words are drawn in room B") { store.savedConversation(other.id)?.messages.first { $0.id == replyID }?.text.hasSuffix(" word39") == true }, "the flush puts every word into room B's reply")
        pump(0.4)
        check(TranscriptDraws.count(other.id) > drawnB, "room B's transcript is drawn with the new words")
        check(TranscriptDraws.count(long.id) == drawnA, "room A's transcript is not drawn again for room B's words (\(TranscriptDraws.count(long.id) - drawnA) extra)")
        watch.cancel()

        // 2. Typing in A doesn't rebuild A's transcript.
        guard let field = ComposerFocus.field(for: long.id, in: window) else { throw nativeFailure("room A's writing space is not mounted") }
        check(window.makeFirstResponder(field) && ComposerFocus.focusedRoom(in: window) == long.id, "the keyboard is in room A's writing space")
        func type(_ text: String) {
            for character in text {
                for kind in [NSEvent.EventType.keyDown, .keyUp] {
                    guard let event = NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                       context: nil, characters: String(character), charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: 0) else { continue }
                    window.sendEvent(event)
                }
                pump(0.03)
            }
        }
        let typedA = TranscriptDraws.count(long.id), parses = BuilderSummary.cacheParses
        let draft = "smooth typing in the long room"
        type(draft)
        check(field.string == draft, "every key landed in room A's writing space")
        check(wait("the draft is committed") { store.conversation.draft == draft }, "the draft is committed to room A")
        pump(0.4)
        check(TranscriptDraws.count(long.id) == typedA, "typing (and the draft commit) never redraws room A's transcript (\(TranscriptDraws.count(long.id) - typedA) extra)")
        check(BuilderSummary.cacheParses == parses, "typing never re-parses a Builder receipt")

        // 3b. Typing while B's reply goes on, then B finishes: A's transcript stays as drawn.
        let streamingA = TranscriptDraws.count(long.id), streamingB = TranscriptDraws.count(other.id)
        var typing = draft
        for word in 40..<80 {
            codex.eventHandler?(.delta(" word\(word)"))
            if word % 8 == 0 { type(" "); typing += " " } else { pump(0.03) }
        }
        type(" more"); typing += " more"
        pump(0.5)
        codex.eventHandler?(.finished(status: "completed", message: nil))
        check(wait("the reply finishes") { store.savedConversation(other.id)?.messages.first { $0.id == replyID }?.state == "completed" }, "Codex's reply in room B finishes")
        pump(0.6)
        check(store.savedConversation(other.id)?.messages.first { $0.id == replyID }?.text.hasSuffix(" word79") == true, "every word of the reply is there")
        check(TranscriptDraws.count(other.id) > streamingB, "room B's transcript is drawn as its reply goes on and finishes")
        check(TranscriptDraws.count(long.id) == streamingA, "room A's transcript is not drawn again while B streams and finishes (\(TranscriptDraws.count(long.id) - streamingA) extra)")
        check(field.string == typing && ComposerFocus.focusedRoom(in: window) == long.id, "keys typed meanwhile all landed, and the keyboard stayed in room A")

        // 4. The draft survives a room switch (caret at its end) and is saved.
        _ = wait("draft committed") { store.conversation.draft == typing }
        check(store.selectConversation(other.id), "switch to room B")
        pump(0.5)
        check(store.selectConversation(long.id), "and back to room A")
        pump(0.6)
        let back = ComposerFocus.field(for: long.id, in: window)
        check(store.conversation.draft == typing && back?.string == typing, "room A's draft is there after the switch, saved and shown")
        if let back { _ = window.makeFirstResponder(back) }
        check(back?.selectedRange() == NSRange(location: typing.utf16.count, length: 0), "the caret comes back at the end of the draft")
        type("!")
        check(back?.string == typing + "!", "the next key lands after what was written, not in front of it")
        _ = wait("draft committed") { store.conversation.draft == typing + "!" }
        check(store.save(), "the library saves")
        let disk = try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: root.appendingPathComponent("workspace.json")))
        check(disk.conversations.first { $0.id == long.id }?.draft == typing + "!", "the saved library holds room A's draft (it is there after a relaunch)")

        // Nothing hidden or lost.
        var kept = true
        for (id, messages) in original {
            let now = Dictionary(uniqueKeysWithValues: disk.conversations.flatMap(\.messages).map { ($0.id.uuidString, [$0.id.uuidString, $0.author, $0.text, $0.state]) })
            kept = kept && messages.allSatisfy { now[$0[0]] == $0 }
            _ = id
        }
        check(kept, "every message of both rooms is still there, unchanged")

        // 3c. B behind A (no column), the same rule.
        defaults.set(SiloNavigator.encode(.init(openIDs: [long.id], focusedID: long.id)), forKey: "silo.deck.v1")
        store.showPanes([]); pump(0.5)
        store.selectConversation(other.id); pump(0.4)
        store.conversation.draft = "Please stream a long reply again."
        _ = wait("room B can send") { store.openRoomState.canSend }
        SmoothTransport.live["codex"] = nil
        store.send()
        check(wait("the second reply starts") { SmoothTransport.live["codex"] != nil }, "a second reply starts in room B")
        check(store.selectConversation(long.id), "room A opens; room B replies behind it")
        pump(0.6)
        let behindA = TranscriptDraws.count(long.id)
        if let codex = SmoothTransport.live["codex"] {
            for word in 0..<40 { codex.eventHandler?(.delta(" again\(word)")); if word % 10 == 0 { pump(0.15) } }
            pump(0.5)
            codex.eventHandler?(.finished(status: "completed", message: nil))
        }
        check(wait("the second reply finishes") { store.savedConversation(other.id)?.messages.last?.state == "completed" }, "the reply behind room A finishes")
        pump(0.5)
        check(TranscriptDraws.count(long.id) == behindA, "a reply behind the open room never redraws it (\(TranscriptDraws.count(long.id) - behindA) extra)")

        // Exercise both controls while a real save is stalled on the background writer.
        func transcript(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, !(scroll.documentView is NSTextView),
               scroll.contentSize.height > 200, scroll.contentView.documentRect.height > scroll.contentSize.height + 200 { return scroll }
            for child in view.subviews { if let found = transcript(child) { return found } }
            return nil
        }
        guard let current = ComposerFocus.field(for: long.id, in: window), window.makeFirstResponder(current),
              let scroll = transcript(window.contentView!) else { throw nativeFailure("Missing long transcript or composer") }
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let unblockedWriter = store.persistenceWriter
        store.persistenceWriter = { data, url in
            started.signal()
            guard release.wait(timeout: .now() + 8) == .success else { throw nativeFailure("Writer timed out") }
            try unblockedWriter(data, url)
        }
        var saveOutcome: Bool?
        Task { @MainActor in saveOutcome = await store.saveDurably() }
        check(wait("writer stalled", 4) { started.wait(timeout: .now()) == .success }, "the background writer is blocked")
        store.persistenceWriter = unblockedWriter
        current.setSelectedRange(NSRange(location: current.string.utf16.count, length: 0))
        let initial = current.string, clip = scroll.contentView
        var moved = 0, longest = 0.0
        for index in 0..<20 {
            let tick = ProcessInfo.processInfo.systemUptime
            let origin = clip.bounds.origin
            let step: CGFloat = origin.y > 80 ? -40 : 40
            clip.scroll(to: NSPoint(x: origin.x, y: origin.y + step))
            scroll.reflectScrolledClipView(clip)
            type("a")
            if clip.bounds.origin.y != origin.y { moved += 1 }
            longest = max(longest, ProcessInfo.processInfo.systemUptime - tick)
            check(current.string == initial + String(repeating: "a", count: index + 1) && saveOutcome == nil, "key \(index + 1) landed before save finished")
        }
        release.signal()
        check(moved == 20, "transcript scrolled on \(moved)/20 steps while saving")
        check(longest < 0.1, "slowest key and scroll including 30 ms pump took \(Int(longest * 1000)) ms")
        check(wait("save completed") { saveOutcome != nil } && saveOutcome == true, "released save completed durably")

        window.orderOut(nil); window.contentView = nil; window.close(); pump(0.2)
        print("TypingSmoothTests: \(passes + failures) checks, \(failures) failures; synthetic transports and a private fixture library only")
        exit(failures == 0 ? 0 : 1)
    }
}
