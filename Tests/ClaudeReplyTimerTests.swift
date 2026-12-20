import Foundation
import AppKit
import Darwin

/// limits-1, item 2: Claude's reply timer. 20 minutes without progress or 60 minutes in all
/// ends the reply; its text stays and Claude stays connected.
///
/// A scripted `claude` (Python, below) stands in for Claude Code, so no provider and no
/// sign-in are involved. The room scenarios run the real store, room and NativeClaudeTransport
/// with the limits scaled down (20 min -> 1 s, 60 min -> 3 s); the real values are checked
/// against the same decision function.
@main struct ClaudeReplyTimerTests {
    static let kept = "PARTIAL-FINDINGS-KEPT so far"
    /// The scripted `claude`: a small Python program, because the runner gates every Swift test
    /// process to its synthetic root. It answers `auth status`, then one `-p` reply per launch,
    /// shaped by the `mode` file in its folder.
    static let fakeClaude = #"""
import json, os, sys, time
def out(v): sys.stdout.write(json.dumps(v) + "\n"); sys.stdout.flush()
args = sys.argv[1:]
if "auth" in args: out({"loggedIn": True, "authMethod": "claude.ai"}); sys.exit(0)
i = args.index("--resume") if "--resume" in args else args.index("--session-id")
sid = args[i + 1]
mode = open("mode").read().strip() if os.path.exists("mode") else "good"
sys.stdin.read()
open("launches-%d" % os.getpid(), "w").write("x")
out({"type": "system", "subtype": "init", "session_id": sid, "tools": []})
def delta(t): out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": t}}})
KEPT = "PARTIAL-FINDINGS-KEPT so far"
if mode == "silent":
    delta(KEPT)
    while True: time.sleep(0.1)
elif mode == "heartbeat":
    delta(KEPT)
    while True:
        time.sleep(0.1)
        out({"type": "stream_event", "event": {"type": "ping"}})
        out({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed"}})
        out({"type": "system", "subtype": "status"})
elif mode == "steady":
    delta(KEPT)
    while True:
        time.sleep(0.1)
        out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "."}}})
else:
    delta("All good.")
    out({"type": "result", "subtype": "success", "is_error": False, "result": "All good."})
"""#

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        let oldBrief = AgentBriefing.folderOverride
        defer { AgentBriefing.folderOverride = oldBrief }
        let root = try NativeTemporaryDirectory.createWorkspace()
        AgentBriefing.folderOverride = root.appendingPathComponent("AboutYou")
        ConnectionLog.folderOverride = root.appendingPathComponent("Diagnostics")
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        let executable = root.appendingPathComponent("claude-fake").path
        try ("#!" + python + "\n" + fakeClaude).write(toFile: executable, atomically: true, encoding: .utf8)
        chmod(executable, 0o700)
        var failures: [String] = [], checks = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; print((ok ? "PASS " : "FAIL ") + label); if !ok { failures.append(label) } }
        let idle: TimeInterval = 1.0, hard: TimeInterval = 3.0

        // The real values, through the decision the transport uses.
        do {
            let start = Date(timeIntervalSince1970: 1_000_000)
            let real = NativeClaudeTransport(directory: root, executable: executable)
            check(real.replyIdleLimit == 20 * 60 && real.replyHardLimit == 60 * 60, "real limits: 20 minutes without progress, 60 minutes in all")
            check(ClaudeReplyLimits.expiry(startedAt: start, lastProgress: start, now: start + 21 * 60) == false, "real: silent 21 minutes ends the reply (no-progress limit)")
            check(ClaudeReplyLimits.expiry(startedAt: start, lastProgress: start + 24 * 60, now: start + 25 * 60) == nil, "real: steady progress runs past 20 minutes")
            check(ClaudeReplyLimits.expiry(startedAt: start, lastProgress: start + 59 * 60 + 50, now: start + 59 * 60 + 59) == nil, "real: steady progress at 59 minutes still runs")
            check(ClaudeReplyLimits.expiry(startedAt: start, lastProgress: start + 60 * 60, now: start + 60 * 60 + 1) == true, "real: nothing passes 60 minutes, progress or not")
            check(ClaudeReplyLimits.message(hard: false, idle: 20 * 60, ceiling: 60 * 60).contains("no progress for 20 minutes"), "real: the silence message names 20 minutes")
            check(ClaudeReplyLimits.message(hard: true, idle: 20 * 60, ceiling: 60 * 60).contains("60 minutes limit"), "real: the ceiling message names 60 minutes")
            check(!ClaudeReplyLimits.isProgress(["type": "rate_limit_event"]) && !ClaudeReplyLimits.isProgress(["type": "stream_event", "event": ["type": "ping"]])
                  && !ClaudeReplyLimits.isProgress(["type": "system", "subtype": "status"]) && !ClaudeReplyLimits.isProgress(["type": "stream_event", "event": ["type": "message_delta"]]),
                  "heartbeats, usage notices and bookkeeping events are not progress")
            check(ClaudeReplyLimits.isProgress(["type": "stream_event", "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "x"]]])
                  && ClaudeReplyLimits.isProgress(["type": "stream_event", "event": ["type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "x"]]])
                  && ClaudeReplyLimits.isProgress(["type": "assistant"]), "text, thinking and tool activity are progress")
        }

        /// The real store and room with Claude's real transport, limits scaled down.
        func room(_ name: String) throws -> (ConversationStore, URL) {
            let dir = root.appendingPathComponent(name), library = dir.appendingPathComponent("library"), helper = dir.appendingPathComponent("claude")
            for folder in [library, helper] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            var project = Project(); project.name = "Synthetic timer " + name; project.participants = ["claude"]
            var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "claude"
            try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
            let store = ConversationStore(directory: library, transportFactory: { agent, _ in
                agent == "claude" ? NativeClaudeTransport(directory: helper, executable: executable, journalFolder: helper.appendingPathComponent("journal"),
                                                          replyIdleLimit: idle, replyHardLimit: hard, replyCheckInterval: 0.05) as NativeAgentTransport
                    : UnavailableRemoteTestTransport(agent: agent)
            }, sqlite: false)
            return (store, helper)
        }
        func claudeReplies(_ store: ConversationStore) -> [Message] { store.conversation.messages.filter { $0.author == (names["claude"] ?? "Claude") } }
        func send(_ store: ConversationStore, _ text: String, seatStates: inout [String]) async throws -> (Message?, TimeInterval) {
            let before = claudeReplies(store).count, started = Date()
            store.conversation.draft = text; store.send()
            let end = Date().addingTimeInterval(20)
            while Date() < end {
                if let state = store.seats["claude"]?.state, seatStates.last != state { seatStates.append(state) }
                let replies = claudeReplies(store)
                if replies.count > before, let last = replies.last, ["completed", "failed", "unconfirmed", "interrupted"].contains(last.state), !store.busy { return (last, Date().timeIntervalSince(started)) }
                try await Task.sleep(for: .milliseconds(10))
            }
            return (claudeReplies(store).last, Date().timeIntervalSince(started))
        }
        func connect(_ store: ConversationStore) async throws {
            await store.start()
            let end = Date().addingTimeInterval(20)
            while store.seats["claude"]?.state != "connected" { guard Date() < end else { throw nativeFailure("Claude never connected: " + store.status + " / " + (store.seats["claude"]?.message ?? "no seat") + " / " + (store.seats["claude"]?.state ?? "")) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        func launches(_ helper: URL) -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: helper.path)) ?? []).filter { $0.hasPrefix("launches-") }.count }

        // a. Silent: ends at the no-progress limit, text kept, still connected, next message answered.
        do {
            print("== a. silent reply (20 min scaled to 1 s)")
            let (store, helper) = try room("silent")
            try "silent".write(to: helper.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            try await connect(store)
            var states: [String] = ["connected"]
            let (reply, took) = try await send(store, "Think about this for a long time.", seatStates: &states)
            print("   reply [\(reply?.state ?? "none")] after \(String(format: "%.2f", took)) s: text=\(reply?.text ?? "") detail=\(reply?.detail ?? "")")
            check(reply?.state == "failed", "a. the silent reply ends")
            check(took >= idle && took < idle + 1.0, "a. it ends at the no-progress limit, not before (\(String(format: "%.2f", took)) s)")
            check(reply?.text.contains(kept) == true, "a. what Claude wrote is kept")
            check((reply?.detail ?? "").contains("no progress") && (reply?.detail ?? "").contains("still connected"), "a. the reply says why it ended and that Claude is still connected")
            check(store.seats["claude"]?.state == "connected" && !states.contains("disconnected"), "a. Claude never showed disconnected")
            try "good".write(to: helper.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            let (next, _) = try await send(store, "Quick question now.", seatStates: &states)
            check(next?.state == "completed" && next?.text.contains("All good.") == true, "a. Claude answers the next message without Reconnect")
            check(launches(helper) == 2 && !states.contains("connecting"), "a. no reconnect: one process per reply, nothing resent (\(launches(helper)) launches)")
            store.disconnect()
        }

        // b. Heartbeats only: pings and usage notices don't hold the reply open.
        do {
            print("== b. heartbeats only")
            let (store, helper) = try room("heartbeat")
            try "heartbeat".write(to: helper.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            try await connect(store)
            var states: [String] = ["connected"]
            let (reply, took) = try await send(store, "Hello?", seatStates: &states)
            print("   reply [\(reply?.state ?? "none")] after \(String(format: "%.2f", took)) s: \(reply?.detail ?? "")")
            check(reply?.state == "failed" && took < idle + 1.0 && (reply?.detail ?? "").contains("no progress"), "b. heartbeats don't count as progress: ends at the silence limit")
            check(reply?.text.contains(kept) == true && store.seats["claude"]?.state == "connected", "b. text kept, Claude still connected")
            store.disconnect()
        }

        // c. Steady progress runs past the silence limit and stops at the ceiling.
        do {
            print("== c. steady progress (60 min scaled to 3 s)")
            let (store, helper) = try room("steady")
            try "steady".write(to: helper.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            try await connect(store)
            var states: [String] = ["connected"]
            let (reply, took) = try await send(store, "Work through this carefully.", seatStates: &states)
            print("   reply [\(reply?.state ?? "none")] after \(String(format: "%.2f", took)) s: \(reply?.detail ?? "")")
            check(took > idle * 2, "c. a reply with steady progress runs past the silence limit (\(String(format: "%.2f", took)) s)")
            check(took >= hard && took < hard + 1.0, "c. nothing passes the ceiling")
            check(reply?.state == "failed" && (reply?.detail ?? "").contains("limit for one reply"), "c. the reply says it reached the ceiling")
            check(reply?.text.contains(kept) == true && store.seats["claude"]?.state == "connected", "c. text kept, Claude still connected")
            store.disconnect()
        }

        print("\(checks - failures.count)/\(checks) Claude reply-timer checks passed")
        if !failures.isEmpty { print("FAILED: " + failures.joined(separator: "; ")); exit(1) }
    }
}
