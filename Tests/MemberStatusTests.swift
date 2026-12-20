import Foundation
import AppKit
import SwiftUI

// focused-update-1, part 1: per-person status chips; the sidebar and composer show whole-room
// status only. Through the real store and NativeRoom with scripted teammates; synthetic library
// only. Lines between HEAD-ONLY BEGIN and HEAD-ONLY END use views and fields this branch adds;
// the base run strips them (logs/scripts/strip-head-only.sh), so ffecc9c fails on behaviour.

@MainActor final class StatusTeammate: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    /// While true, a reply streams its first words and then waits for `release()`.
    var hold = false
    private var held = false
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(5))
            if self.hold { self.held = true; self.eventHandler?(.delta("Working on it, part one. ")); return }
            self.eventHandler?(.delta("Reply from \(self.agent).")); self.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func release() {
        guard held else { return }
        held = false; hold = false
        eventHandler?(.delta("Part two, finished.")); eventHandler?(.finished(status: "completed", message: nil))
    }
    func drop() { eventHandler?(.disconnected(message: "Synthetic drop.", uncertain: false)) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

private final class StatusWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

@main struct MemberStatusTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var failures = 0
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        var storeRef: ConversationStore?
        func wait(_ label: String, seconds: Double = 20, _ predicate: () -> Bool) async {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else {
                    print("FAIL timed out: \(label) (status: \(storeRef?.status ?? ""))"); failures += 1; return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        let oldBrief = AgentBriefing.folderOverride
        defer { AgentBriefing.folderOverride = oldBrief }
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("MemberStatus-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        var preferences = WorkspacePreferences(); preferences.localOpenClawDisplayName = "Eve"
        var project = Project(); project.name = "Synthetic status"; project.participants = ["claude", "codex", "eve"]
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"; team.recipient = "claude,codex,eve"
        try JSONEncoder().encode(ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
        var made: [String: [StatusTeammate]] = [:]
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            let t = StatusTeammate(agent); made[agent, default: []].append(t); return t
        }, sqlite: false)
        guard store.storageError == nil else { print("FAIL: library"); exit(1) }
        storeRef = store
        await store.start()
        let everyone = ["claude", "codex", "eve"]
        await wait("room connects") { !store.connecting && everyone.allSatisfy { store.seats[$0]?.state == "connected" } }
        let room = store.conversation.id
        func latest(_ agent: String) -> StatusTeammate? { made[agent]?.last }
        func send(_ text: String, to recipients: String) { store.conversation.recipient = recipients; store.conversation.draft = text; store.send() }

        // Eve drops out of this room.
        latest("eve")?.drop()
        await wait("Eve disconnected") { store.seats["eve"]?.state == "disconnected" }

        // The sidebar row and the composer show whole-room status only.
        store.conversation.recipient = "claude,codex,eve"; store.conversation.draft = "Draft for everyone."
        let activity = store.sidebarRoomActivity(store.conversation).steady
        check(activity.light == .ready && !(activity.detail ?? "").contains("Eve"), "the sidebar row shows the whole room (ready), not Eve's own state (\(activity.light), \(activity.detail ?? "no detail"))")
        check(store.columnState(room)?.needsConnection == false, "no room-wide warning while a selected teammate can receive the message")
        check(store.sendBlockedReason == nil && store.canSubmit, "Send stays available: Claude and Codex can receive it (\(store.sendBlockedReason ?? "no reason"))")
        store.conversation.recipient = "eve"
        check(store.columnState(room)?.needsConnection == true && store.sendBlockedReason?.contains("Eve") == true, "the room-wide warning appears when no selected teammate can receive it (\(store.sendBlockedReason ?? "none"))")
        store.conversation.draft = ""
        // HEAD-ONLY BEGIN
        let state = store.columnState(room)
        check(state?.disconnected == ["eve"], "Eve's chip is marked disconnected in this room, and only hers (\(state.map { Array($0.disconnected).sorted() } ?? []))")
        // HEAD-ONLY END

        // A message to everyone reaches Claude and Codex now, and names Eve on the message.
        let claudeSends = latest("claude")?.prompts.count ?? 0, codexSends = latest("codex")?.prompts.count ?? 0
        send("Everyone, please look at the plan.", to: "claude,codex,eve")
        await wait("Claude and Codex reply") { !store.busy && (latest("claude")?.prompts.count ?? 0) == claudeSends + 1 && (latest("codex")?.prompts.count ?? 0) == codexSends + 1 }
        check((latest("claude")?.prompts.count ?? 0) == claudeSends + 1 && (latest("codex")?.prompts.count ?? 0) == codexSends + 1, "a message to everyone reaches Claude and Codex while Eve is disconnected")
        let sent = store.conversation.messages.last { $0.author == "Jason" }
        let encoded = sent.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        check(encoded.contains("\"missedHandoffs\"") && encoded.contains("disconnected in this room"), "the message says it didn't reach Eve, and why")

        // Claude starts a long reply on his own.
        latest("claude")?.hold = true
        send("Claude, a long one please.", to: "claude")
        await wait("Claude is mid-reply") { store.busy && store.isWorking("claude") && store.conversation.messages.contains { $0.author == "Claude" && $0.state == "streaming" } }
        let statusDuringReply = store.status

        // Reconnect Eve only, while Claude's reply is still in progress.
        let eveConnects = made["eve"]?.count ?? 0, codexMade = made["codex"]?.count ?? 0, claudeMade = made["claude"]?.count ?? 0
        let claudeTransport = latest("claude")
        // HEAD-ONLY BEGIN
        // The chip's own Reconnect action (the same closure its menu item runs).
        let chip = RoomPaneControls.pills(store: store, room: room).content("eve")
        check(chip.disconnected && chip.reconnect != nil, "Eve's chip offers Reconnect Eve")
        let busyChip = RoomPaneControls.pills(store: store, room: room).content("claude")
        check(busyChip.working && !busyChip.disconnected, "Claude's chip keeps the red Stop square while he replies, with no ! circle")
        chip.reconnect?()
        // HEAD-ONLY END
        store.retryTeammate("eve", in: room)
        await wait("Eve reconnects during Claude's reply") { store.seats["eve"]?.state == "connected" }
        check(store.seats["eve"]?.state == "connected" && (made["eve"]?.count ?? 0) == eveConnects + 1, "Eve reconnects on her own while Claude is still replying")
        check(store.isWorking("claude") && store.conversation.messages.contains { $0.author == "Claude" && $0.state == "streaming" }, "Claude's reply in progress is not interrupted")
        check((made["codex"]?.count ?? 0) == codexMade && (made["claude"]?.count ?? 0) == claudeMade && latest("claude") === claudeTransport, "nobody else is reconnected")
        check(store.status == statusDuringReply, "the reply's status line is left alone (\(store.status))")
        claudeTransport?.release()
        await wait("Claude finishes") { !store.busy }
        let claudeReply = store.conversation.messages.last { $0.author == "Claude" }
        check(claudeReply?.state == "completed" && claudeReply?.text.contains("Part two, finished.") == true, "Claude's reply finishes in full")

        // HEAD-ONLY BEGIN
        // The views: a red circle with ! on the chip and beside the name in Participants.
        latest("eve")?.drop()
        await wait("Eve drops again") { store.seats["eve"]?.state == "disconnected" }
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: name)) }
        let view = VStack(alignment: .leading) {
            HStack { RoomPaneControls.pills(store: store, room: room) }
            SidebarParticipantRow(agent: "eve", name: "Eve", accountAction: nil, connections: [], disconnectedHere: store.openRoomState.disconnected.contains("eve"),
                                  reconnect: { store.retryTeammate("eve", in: room) }) { _ in EmptyView() }
        }.padding().frame(width: 520, height: 200)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 200)
        let window = StatusWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        for _ in 0..<30 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func texts(_ node: NSObject, _ depth: Int = 0) -> [String] {
            guard depth < 60 else { return [] }
            var out: [String] = []
            for key in ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"] where node.responds(to: NSSelectorFromString(key)) {
                if let value = node.value(forKey: key) as? String, !value.isEmpty { out.append(value) }
            }
            let children = node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : []
            return out + children.flatMap { texts($0, depth + 1) }
        }
        let seen = texts(host)
        print("    accessibility: \(seen)")
        check(seen.contains("Eve disconnected in Collaboration"), "the chip shows the red ! circle for Eve")
        // Polish 1 (Jason, Nov 30): the red ! stays; the red "Disconnected in this room" words are gone.
        check(!seen.contains("Disconnected in this room") && seen.contains("Eve disconnected in this room"), "Agents shows the red ! circle next to Eve, without the red \"Disconnected in this room\" words")
        check(!seen.contains("Stop Eve") && !seen.contains("Stop Claude"), "no Stop square while nobody is replying (the red square is Stop only)")
        // Click Eve's ! circle: it offers "Reconnect Eve", and that reconnects Eve only.
        func find(_ node: NSObject, _ label: String, _ depth: Int = 0) -> NSObject? {
            guard depth < 60 else { return nil }
            if node.responds(to: NSSelectorFromString("accessibilityLabel")), node.value(forKey: "accessibilityLabel") as? String == label { return node }
            let children = node.responds(to: NSSelectorFromString("accessibilityChildren")) ? (node.value(forKey: "accessibilityChildren") as? [NSObject]) ?? [] : []
            for child in children { if let hit = find(child, label, depth + 1) { return hit } }
            return nil
        }
        func pump() { for _ in 0..<25 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded(); window.displayIfNeeded() } }
        let badge = find(host, "Eve disconnected in Collaboration")
        _ = badge?.perform(NSSelectorFromString("accessibilityPerformPress"))
        pump()
        let popover = NSApp.windows.first { String(describing: type(of: $0)).contains("Popover") && $0.isVisible }
        let offer = popover?.contentView.flatMap { find($0, "Reconnect Eve") }
        check(badge != nil && offer != nil, "clicking Eve's ! circle offers “Reconnect Eve”")
        let eveBefore = made["eve"]?.count ?? 0, othersBefore = (made["claude"]?.count ?? 0) + (made["codex"]?.count ?? 0)
        _ = offer?.perform(NSSelectorFromString("accessibilityPerformPress"))
        await wait("Eve reconnects from the chip") { store.seats["eve"]?.state == "connected" }
        check((made["eve"]?.count ?? 0) == eveBefore + 1 && (made["claude"]?.count ?? 0) + (made["codex"]?.count ?? 0) == othersBefore, "“Reconnect Eve” reconnects Eve and nobody else")
        window.orderOut(nil)
        // HEAD-ONLY END

        store.shutdown()
        print(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
