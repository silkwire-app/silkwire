import Foundation

// Synthetic ACP transcripts only. No executable, browser, account or network.
@main struct GrokBuildRPCTests {
    static func packet(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) + Data([10])
    }
    static func object(_ data: Data) throws -> [String: Any] { try JSONSerialization.jsonObject(with: data) as! [String: Any] }
    static func id(_ data: Data) throws -> String { try object(data)["id"] as! String }
    static func response(_ id: String, _ result: [String: Any]) throws -> Data { try packet(["jsonrpc": "2.0", "id": id, "result": result]) }
    static func sent(_ events: [GrokBuildRPC.Event]) -> Data {
        guard case .send(let data)? = events.first else { fatalError("Expected fixture send") }
        return data
    }
    static func update(_ text: String, session: String = "fixture", kind: String = "agent_message_chunk", promptID: String? = nil) throws -> Data {
        var params: [String: Any] = ["sessionId": session, "update": ["sessionUpdate": kind, "content": ["type": "text", "text": text]]]
        if let promptID { params["_meta"] = ["promptId": promptID] }
        return try packet(["jsonrpc": "2.0", "method": "session/update", "params": params])
    }
    static func connect(_ rpc: inout GrokBuildRPC) throws -> [GrokBuildRPC.Event] {
        let hello = try rpc.start()
        let auth = try rpc.receive(response(id(hello), ["protocolVersion": 1, "authMethods": [["id": "cached_token"]]]))
        return try rpc.receive(response(id(sent(auth)), [:]))
    }
    /// grok-builtin-tools-off-1: Grok 1.0.104's `_x.ai/session/info` answer (shape copied live, Dec 13).
    static func info(agent: Any? = GrokHelperConfiguration.agentProfileName, tools: Any? = 0, session: Any? = "fixture") -> [String: Any] {
        var context: [String: Any] = ["toolCallCount": 0, "messageCount": 2]
        if let tools { context["toolDefinitionsCount"] = tools }
        var inner: [String: Any] = ["model": "grok-4.7", "context": context]
        if let session { inner["sessionId"] = session }
        if let agent { inner["agentName"] = agent }
        return ["result": inner]
    }
    static func ready(_ rpc: inout GrokBuildRPC) throws {
        _ = try connect(&rpc)
        let session = try rpc.createSession(cwd: "/synthetic/project")
        let check = try rpc.receive(response(id(session), ["sessionId": "fixture"]))
        if rpc.requiredAgent != nil { _ = try rpc.receive(response(id(sent(check)), info())) }
    }
    static func main() throws {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if !value { failures += 1 }
            print((value ? "PASS " : "FAIL ") + label)
        }
        func expect(_ failure: GrokBuildRPC.Failure, _ label: String, _ body: () throws -> Void) {
            do { try body(); check(false, label) }
            catch let actual as GrokBuildRPC.Failure { check(actual == failure, label) }
            catch { check(false, label) }
        }
        var refusedTurn = GrokBuildRPC()
        try ready(&refusedTurn)
        let refusedTurnPrompt = try refusedTurn.prompt("Synthetic request")
        check(try refusedTurn.receive(update("Received partial")) == [.text("Received partial")], "Grok partial delivered before refusal")
        let refusalEvents = try refusedTurn.receive(packet(["jsonrpc": "2.0", "id": id(refusedTurnPrompt), "error": ["code": -32010, "data": ["code": "refusal"], "message": "FAKE_SECRET"]]))
        if case .promptRejected(let failure, _, _)? = refusalEvents.last {
            check(failure == .providerRefused && !GrokBuildChannel.sanitized(failure).localizedDescription.contains("FAKE_SECRET"), "Grok structured refusal sanitized")
        } else { check(false, "Grok refusal event") }
        check(refusedTurn.state == .ready && refusedTurn.sessionID == "fixture", "Grok refusal keeps session without automatic prompt")
        var initial = GrokBuildRPC()
        let hello = try object(initial.start())
        let helloParams = hello["params"] as! [String: Any]
        check(hello["method"] as? String == "initialize", "start only initializes ACP")
        check((helloParams["clientCapabilities"] as? [String: Any])?.isEmpty == true, "no filesystem or terminal capabilities")
        expect(.invalidState, "no session before authentication") { _ = try initial.createSession(cwd: "/synthetic") }
        expect(.invalidState, "no readiness prompt") { _ = try initial.prompt("hello") }
        var rpc = GrokBuildRPC()
        check(try connect(&rpc) == [.connected], "authentication emits only connected")
        check(rpc.state == .connected && rpc.sessionID == nil, "login does not create a conversation")
        expect(.invalidState, "relative directory rejected") { _ = try rpc.createSession(cwd: "relative") }
        let session = try rpc.createSession(cwd: "/synthetic/project")
        let params = try object(session)["params"] as! [String: Any]
        check((params["mcpServers"] as? [String])?.isEmpty == true, "no implicit MCP servers")
        let toolCheck = try rpc.receive(response(id(session), ["sessionId": "fixture"]))
        let toolCheckRequest = try object(sent(toolCheck))
        check(toolCheck.count == 1 && toolCheckRequest["method"] as? String == "_x.ai/session/info" && (toolCheckRequest["params"] as? [String: Any])?["sessionId"] as? String == "fixture" && rpc.state == .creatingSession,
              "grok-builtin-tools-off-1: a new session is not ready until Grok reports its tools (_x.ai/session/info)")
        expect(.invalidState, "no prompt while the tool check is open") { var early = rpc; _ = try early.prompt("too soon") }
        check(try rpc.receive(response(id(sent(toolCheck)), info())) == [.sessionReady("fixture")] && rpc.toolsConfirmedOff && rpc.offeredToolCount == 0, "explicit session ready once Grok reports Silkwire's profile and no tools")
        expect(.invalidState, "empty prompt rejected") { _ = try rpc.prompt("   ") }
        let prompt = try rpc.prompt("Build an idea")
        expect(.invalidState, "concurrent prompt rejected") { _ = try rpc.prompt("second") }
        check(try rpc.receive(update("other", session: "other")) == [], "cross-session text ignored")
        check(try rpc.receive(update("thought", kind: "agent_thought_chunk")) == [], "thoughts not shown as reply text")
        var measured = rpc
        check(try measured.receive(update("private thought", kind: "agent_thought_chunk", promptID: "current")) == [.progress], "matched thought renews the deadline without exposing content")
        check(try measured.receive(update("", kind: "auto_compact_completed")) == [.compacted, .progress], "active-session compaction renews the deadline and resets retained context")
        check(try measured.receive(update("", session: "other", kind: "auto_compact_completed")) == [], "another session cannot renew the deadline")
        var chunks: [GrokBuildRPC.Event] = []
        for byte in try update("Hello 🕸️") { chunks += try rpc.receive(Data([byte])) }
        check(chunks == [.text("Hello 🕸️")], "split UTF-8 preserved")
        check(try rpc.receive(response("unknown", [:])) == [] && rpc.state == .replying, "unknown response cannot complete turn")
        check(try rpc.receive(response(id(prompt), ["stopReason": "end_turn"])) == [.fenced(false), .completed("end_turn")], "matching response completes turn; without promptIds it is reported unfenced")
        check(rpc.state == .ready, "next explicit turn allowed")
        var lateCopy = rpc
        expect(.ambiguousCompletion, "live session: reply text between turns ends the generation (never silently dropped)") { _ = try lateCopy.receive(update("late")) }
        check(try rpc.receive(update("between turns", kind: "available_commands_update")) == [], "non-reply updates between turns are harmless")
        for method in ["fs/read_text_file", "fs/write_text_file", "terminal/create", "unknown/method", "session/request_permission"] {
            let request = try packet(["jsonrpc": "2.0", "id": 42, "method": method, "params": ["sessionId": "other"]])
            let denied = try object(sent(rpc.receive(request)))
            if method == "session/request_permission" {
                let result = denied["result"] as? [String: Any]
                check((result?["outcome"] as? [String: Any])?["outcome"] as? String == "cancelled", "permission denied")
            } else {
                check((denied["error"] as? [String: Any])?["code"] as? Int == -32601, "denied " + method)
                check((denied["error"] as? [String: Any])?["message"] as? String == "Not available in Silkwire.", "grok-stay-connected: \(method) is refused as \"Not available in Silkwire.\"")
            }
            check(denied["id"] as? Int == 42, "denial correlation preserved")
        }
        _ = try rpc.prompt("cancel")
        let cancel = try rpc.cancel()!
        check(try object(cancel)["method"] as? String == "session/cancel", "cancel notification")
        check(rpc.state == .closed && rpc.sessionID == nil, "cancel terminally fences instance")
        check(try rpc.receive(update("after cancel")) == [], "cancelled generation ignores events")
        expect(.invalidState, "closed instance cannot restart") { _ = try rpc.start() }
        var noAuth = GrokBuildRPC()
        let noAuthHello = try noAuth.start()
        expect(.signInRequired, "no silent API key fallback") { _ = try noAuth.receive(response(id(noAuthHello), ["protocolVersion": 1, "authMethods": [["id": "xai.api_key"]]])) }
        check(noAuth.state == .failed, "missing auth fails closed")
        var rejected = GrokBuildRPC()
        let rejectedHello = try rejected.start()
        let auth = try rejected.receive(response(id(rejectedHello), ["protocolVersion": 1, "authMethods": [["id": "cached_token"]]]))
        expect(.signInRequired, "rejected login never connected") { _ = try rejected.receive(packet(["jsonrpc": "2.0", "id": id(sent(auth)), "error": ["code": -1, "message": "fixture-sensitive-detail"]])) }
        var version = GrokBuildRPC()
        let versionHello = try version.start()
        expect(.unsupportedVersion, "unsupported ACP version") { _ = try version.receive(response(id(versionHello), ["protocolVersion": 99])) }
        var malformed = GrokBuildRPC()
        _ = try malformed.start()
        expect(.invalidMessage, "malformed JSON sanitized") { _ = try malformed.receive(Data("not-json\n".utf8)) }
        var bounded = GrokBuildRPC(lineLimit: 16)
        expect(.outputLimit, "unterminated data bounded") { _ = try bounded.receive(Data(repeating: 65, count: 17)) }
        var output = GrokBuildRPC(replyLimit: 3)
        try ready(&output)
        _ = try output.prompt("go")
        _ = try output.receive(update("abc"))
        expect(.replyTooLong, "total reply bounded across chunks (limits-1: its own reason, not a protocol break)") { _ = try output.receive(update("d")) }
        check(output.state == .failed, "oversized reply fails closed")
        var timeout = GrokBuildRPC()
        _ = try timeout.start()
        expect(.timedOut, "deadline terminal failure") { try timeout.timedOut() }
        check(try timeout.receive(response("silkwire-grok-1", [:])) == [], "timeout ignores delayed response")
        var eof = GrokBuildRPC()
        _ = try eof.start()
        expect(.connectionClosed, "EOF fails pending handshake") { try eof.endOfFile() }
        check(eof.state == .failed, "EOF not ready")
        var booleanVersion = GrokBuildRPC()
        let booleanHello = try booleanVersion.start()
        expect(.unsupportedVersion, "boolean is not an ACP protocol version") { _ = try booleanVersion.receive(response(id(booleanHello), ["protocolVersion": true])) }
        var strict = GrokBuildRPC(singlePrompt: true)
        try ready(&strict)
        let strictPrompt = try strict.prompt("one prompt")
        _ = try strict.receive(update("bounded"))
        _ = try strict.receive(response(id(strictPrompt), ["stopReason": "end_turn"]))
        try strict.finishCompletedStream()
        expect(.invalidState, "single-prompt owner cannot reuse an ACP session for a later turn") { _ = try strict.prompt("forbidden second prompt") }
        expect(.ambiguousCompletion, "post-completion same-session chunk is an explicit failure") { _ = try strict.receive(update("late")) }
        var tail = GrokBuildRPC(singlePrompt: true)
        try ready(&tail)
        let tailPrompt = try tail.prompt("tail")
        _ = try tail.receive(response(id(tailPrompt), ["stopReason": "end_turn"]))
        _ = try tail.receive(Data("{unterminated".utf8))
        expect(.invalidMessage, "completion cannot conceal an unterminated JSON tail") { try tail.finishCompletedStream() }
        // grok-stay-connected (Dec 2): an announced tool is not a run. A refused permission request
        // selects the helper's reject option; a tool that starts without approval ends the reply.
        var tool = GrokBuildRPC(singlePrompt: true)
        try ready(&tool); _ = try tool.prompt("tool")
        func toolFrame(_ status: String?, id callID: String = "call-1", title: String = "run_terminal_command", kind: String = "tool_call") throws -> Data {
            var body: [String: Any] = ["sessionUpdate": kind, "toolCallId": callID, "title": title, "kind": "execute"]
            if let status { body["status"] = status }
            return try packet(["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": "fixture", "update": body]])
        }
        check(try tool.receive(toolFrame("pending")) == [.toolActivity("run_terminal_command", "announced"), .progress] && tool.state == .replying, "an announced (pending) tool keeps the turn going")
        let ask = try tool.receive(packet(["jsonrpc": "2.0", "id": 7, "method": "session/request_permission", "params": ["sessionId": "fixture",
            "toolCall": ["toolCallId": "call-1", "title": "run_terminal_command"],
            "options": [["optionId": "yes", "kind": "allow_once"], ["optionId": "no", "kind": "reject_once"]]]]))
        let outcome = ((try object(sent(ask)))["result"] as? [String: Any])?["outcome"] as? [String: Any]
        check(outcome?["outcome"] as? String == "selected" && outcome?["optionId"] as? String == "no", "a permission request is refused with the reject option, not a turn cancel")
        check(ask.dropFirst().first == .toolActivity("run_terminal_command", "refused"), "the refusal names the tool")
        check(try tool.receive(toolFrame("failed", kind: "tool_call_update")) == [.toolActivity("run_terminal_command", "blocked"), .progress] && tool.state == .replying, "grok-builtin-tools-off-1: refused, then reported failed and never in progress: blocked, and the turn goes on")
        var unasked = GrokBuildRPC(singlePrompt: true)
        try ready(&unasked); _ = try unasked.prompt("tool")
        _ = try unasked.receive(toolFrame("pending"))
        // Review fix (Dec 13): the zero-tool check alone never makes a reported failure "blocked".
        check(unasked.toolsConfirmedOff && (try unasked.receive(toolFrame("failed", kind: "tool_call_update"))) == [.toolActivity("run_terminal_command", "failed"), .progress] && unasked.state == .replying,
              "regression: even in a session confirmed to offer no tool, a call Silkwire didn't refuse that reports failure is only \"failed\", never blocked")
        _ = try unasked.receive(toolFrame("pending", id: "call-2"))
        check(try unasked.receive(toolFrame("failed", id: "call-2", kind: "tool_call_update")) == [.toolActivity("run_terminal_command", "failed"), .progress], "regression: and so is the next one in the same session")
        var unconfirmed = GrokBuildRPC(singlePrompt: true, requiredAgent: nil)
        try ready(&unconfirmed); _ = try unconfirmed.prompt("tool")
        _ = try unconfirmed.receive(toolFrame("pending"))
        check(!unconfirmed.toolsConfirmedOff && (try unconfirmed.receive(toolFrame("failed", kind: "tool_call_update"))) == [.toolActivity("run_terminal_command", "failed"), .progress], "without a tool check (control run only), a call Silkwire didn't refuse that reports failure is only \"failed\", never blocked")
        check(GrokBuildRPC.toolName(["title": "Run `ls -la ~/private`", "kind": "execute"]) == "execute" && GrokBuildRPC.toolName(["title": "Read /Users/someone/notes.md"]) == "unrecognized tool", "a title with arguments or a path is never used as the name")
        // grok-stay-connected-2: names come only from fixed lists. A bare path (slashes, no
        // spaces) used to pass the old character filter; it is now "unrecognized tool".
        for title in ["/Users/someone/private/notes.md", "~/Library/Keychains/login.keychain-db", "docs/new", "a/b", "../../etc/passwd", "mystery_tool", "read_file2", ""] {
            check(GrokBuildRPC.toolName(["title": title]) == "unrecognized tool" && GrokBuildRPC.toolName(["title": title, "kind": "other"]) == "unrecognized tool" && GrokBuildRPC.toolName(["title": title, "kind": title]) == "unrecognized tool",
                  "a name not on the fixed list is \"unrecognized tool\" (\(title.isEmpty ? "empty" : title))")
        }
        check(GrokBuildRPC.toolName(["title": "/Users/someone/notes.md", "kind": "read"]) == "read", "a path title with a known ACP kind is named by the kind only")
        check(GrokBuildRPC.toolName(nil) == "unrecognized tool" && GrokBuildRPC.toolName(["title": 7]) == "unrecognized tool", "no name, or a name that isn't text, is \"unrecognized tool\"")
        check(GrokBuildRPC.knownTools.allSatisfy { GrokBuildRPC.toolName(["title": $0]) == $0 }, "each of Grok's documented built-in tools is named as itself")
        check(GrokBuildRPC.clientCallName("terminal/create") == "terminal/create" && GrokBuildRPC.clientCallName("fs/read_text_file") == "fs/read_text_file"
              && GrokBuildRPC.clientCallName("/Users/someone/x") == "unrecognized tool" && GrokBuildRPC.clientCallName("terminal/create/../x") == "unrecognized tool" && GrokBuildRPC.clientCallName("_x/anything") == "unrecognized tool",
              "a client call is named only by an ACP client method on the fixed list")
        var pathTool = GrokBuildRPC(singlePrompt: true)
        try ready(&pathTool); _ = try pathTool.prompt("tool")
        check(try pathTool.receive(toolFrame("pending", title: "/Users/someone/private/notes.md")) == [.toolActivity("execute", "announced"), .progress], "a path title is never the event's name (named by its kind)")
        let pathCall = try pathTool.receive(packet(["jsonrpc": "2.0", "id": 8, "method": "/Users/someone/private/run", "params": ["sessionId": "fixture"]]))
        check(pathCall.dropFirst().first == .toolActivity("unrecognized tool", "blocked"), "a client call whose method is a path is blocked (only Silkwire could run it) and named \"unrecognized tool\"")
        // No Reject choice: the safe Cancelled answer is kept, and reported as cancelling his turn.
        var noReject = GrokBuildRPC(singlePrompt: true)
        try ready(&noReject); _ = try noReject.prompt("tool")
        let noRejectAsk = try noReject.receive(packet(["jsonrpc": "2.0", "id": 9, "method": "session/request_permission", "params": ["sessionId": "fixture",
            "toolCall": ["toolCallId": "call-9", "title": "run_terminal_command"],
            "options": [["optionId": "yes", "kind": "allow_once"], ["optionId": "always", "kind": "allow_always"]]]]))
        let noRejectOutcome = ((try object(sent(noRejectAsk)))["result"] as? [String: Any])?["outcome"] as? [String: Any]
        check(noRejectOutcome?["outcome"] as? String == "cancelled" && noRejectOutcome?["optionId"] == nil, "a request with no Reject choice is answered Cancelled, never an Allow option")
        check(noRejectAsk.dropFirst().first == .toolActivity("run_terminal_command", "cancelled-turn"), "and is reported as cancelling Grok's turn, not as a refusal")
        var ran = GrokBuildRPC(singlePrompt: true)
        try ready(&ran); _ = try ran.prompt("tool")
        check(try ran.receive(toolFrame("in_progress", title: "read_file")) == [.toolActivity("read_file", "ran:in_progress")] && ran.state == .failed, "a tool that starts without approval ends this process's reply")
        var ranUnknown = GrokBuildRPC(singlePrompt: true)
        try ready(&ranUnknown); _ = try ranUnknown.prompt("tool")
        check(try ranUnknown.receive(toolFrame("/Users/someone/status", title: "read_file")) == [.toolActivity("read_file", "ran:unrecognized")] && ranUnknown.state == .failed, "a status Silkwire doesn't know ends the reply too, and is never echoed")
        // Live sessions (one ACP session, many prompts): promptId fencing.
        var fenced = GrokBuildRPC()
        try ready(&fenced)
        let first = try fenced.prompt("turn one")
        check(try fenced.receive(update("one", promptID: "p1")) == [.text("one")], "live turn 1 text accepted")
        check(try fenced.receive(response(id(first), ["stopReason": "end_turn", "_meta": ["promptId": "p1"]])) == [.finishedID("p1"), .fenced(true), .completed("end_turn")] && fenced.lastPromptFenced, "chunks and response with one promptId: fenced")
        let second = try fenced.prompt("turn two")
        check(fenced.state == .replying, "same session takes a second prompt")
        var foreign = fenced
        check(try foreign.receive(update("LATE FROM ONE", promptID: "p1")) == [] && foreign.state == .replying, "a late piece of a finished prompt, arriving first in the next turn, is dropped before any text is returned")
        check(try foreign.receive(update("two", promptID: "p2")) == [.text("two")] && foreign.lateChunksDropped == 1, "the next turn's own text still comes through")
        check(try foreign.receive(update("LATE AGAIN", promptID: "p1")) == [], "a late piece in the middle of the next turn is dropped too")
        check(try foreign.receive(response(id(second), ["stopReason": "end_turn", "_meta": ["promptId": "p2"]])) == [.finishedID("p2"), .fenced(true), .completed("end_turn")], "the next turn completes fenced on its own ID")
        var stranger = fenced
        _ = try stranger.receive(update("two", promptID: "p2"))
        expect(.ambiguousCompletion, "a second unknown prompt ID inside one turn fails it") { _ = try stranger.receive(update("who", promptID: "p9")) }
        var anonymous = fenced
        expect(.ambiguousCompletion, "once IDs are established, reply text without an ID fails the turn") { _ = try anonymous.receive(update("no id")) }
        var mismatch = fenced
        expect(.ambiguousCompletion, "a response naming another prompt fails the turn") {
            _ = try mismatch.receive(update("two", promptID: "p2")); _ = try mismatch.receive(response(id(second), ["stopReason": "end_turn", "_meta": ["promptId": "p1"]]))
        }
        _ = try fenced.receive(update("two", promptID: "p2"))
        check(try fenced.receive(response(id(second), ["stopReason": "end_turn", "_meta": ["promptId": "p2"]])) == [.finishedID("p2"), .fenced(true), .completed("end_turn")], "turn 2 in the same session is fenced on its own promptId")
        var liveTool = GrokBuildRPC()
        try ready(&liveTool); _ = try liveTool.prompt("tool")
        check(try liveTool.receive(update("announced", kind: "tool_call")) == [.toolActivity("unrecognized tool", "announced"), .progress] && liveTool.state == .replying, "live sessions: an announced tool keeps the turn going")
        check(try liveTool.receive(packet(["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": "fixture", "update": ["sessionUpdate": "tool_call_update", "toolCallId": "x", "status": "completed"]]])) == [.toolActivity("unrecognized tool", "ran:completed")] && liveTool.state == .failed, "live sessions: a tool that completed without approval ends the reply")
        // Resume: a new process continues the same session; a refusal is not a broken connection.
        var resumed = GrokBuildRPC()
        _ = try connect(&resumed)
        let resume = try resumed.resumeSession("fixture", cwd: "/synthetic/project")
        check((try object(resume))["method"] as? String == "session/resume", "resume uses ACP session/resume")
        let resumeCheck = try resumed.receive(response(id(resume), [:]))
        check((try object(sent(resumeCheck)))["method"] as? String == "_x.ai/session/info" && resumed.state == .creatingSession, "grok-builtin-tools-off-1: a resumed session is checked again (the profile isn't stored with it)")
        check(try resumed.receive(response(id(sent(resumeCheck)), info())) == [.sessionReady("fixture")] && resumed.state == .ready, "resumed session is ready without session/new")
        var resumedOn = GrokBuildRPC()
        _ = try connect(&resumedOn)
        let resumeOn = try resumedOn.resumeSession("fixture", cwd: "/synthetic/project")
        let resumeOnCheck = try resumedOn.receive(response(id(resumeOn), [:]))
        expect(.builtInToolsNotOff, "a resumed session reporting Grok's default agent and 24 tools is never ready") { _ = try resumedOn.receive(response(id(sent(resumeOnCheck)), info(agent: "grok-build-plan", tools: 24))) }
        check(resumedOn.state == .failed && resumedOn.sessionID == nil, "and fails closed")
        // Review fix (Dec 13): a resumed session's report must name that exact session too.
        for (label, session) in [("no session ID", nil as Any?), ("another session's ID", "other" as Any?)] {
            var resumed = GrokBuildRPC()
            _ = try connect(&resumed)
            let asked = try resumed.receive(response(id(try resumed.resumeSession("fixture", cwd: "/synthetic/project")), [:]))
            expect(.builtInToolsNotOff, "regression: a resumed session whose report has \(label) is never ready") { _ = try resumed.receive(response(id(sent(asked)), info(session: session))) }
            check(resumed.state == .failed && resumed.sessionID == nil && !resumed.toolsConfirmedOff, "regression: resume with \(label) fails closed and keeps no session")
            expect(.invalidState, "regression: resume with \(label) takes no prompt") { _ = try resumed.prompt("hello") }
        }
        for recovering in [false, true] {
            var peer = GrokBuildRPC()
            _ = try connect(&peer)
            let original = "caf\u{e9}", other = "cafe\u{301}"
            let request = try recovering ? peer.resumeSession(original, cwd: "/synthetic/project") : peer.createSession(cwd: "/synthetic/project")
            let asked = try peer.receive(response(id(request), recovering ? [:] : ["sessionId": original]))
            let path = recovering ? "resume" : "new"
            expect(.builtInToolsNotOff, "\(path): canonically equivalent but byte-distinct session ID rejected") {
                _ = try peer.receive(response(id(sent(asked)), info(session: other)))
            }
            check(peer.state == .failed && peer.sessionID == nil && !peer.toolsConfirmedOff, "\(path): no session kept for a different ID encoding")
            expect(.invalidState, "\(path): different ID encoding takes no prompt") { _ = try peer.prompt("hello") }
        }
        var refused = GrokBuildRPC()
        _ = try connect(&refused)
        let refusedResume = try refused.resumeSession("gone", cwd: "/synthetic/project")
        check(try refused.receive(packet(["jsonrpc": "2.0", "id": id(refusedResume), "error": ["code": -32002, "message": "not found"]])) == [.resumeRefused] && refused.state == .connected && refused.sessionID == nil, "refused resume leaves the connection usable for session/new")
        var single = GrokBuildRPC(singlePrompt: true)
        _ = try connect(&single)
        expect(.invalidState, "single-prompt owners never resume") { _ = try single.resumeSession("fixture", cwd: "/synthetic/project") }
        var configured = GrokBuildRPC()
        try ready(&configured)
        let option = try configured.setOption(configID: "reasoning_effort", value: "high")
        let sentOption = try object(option)
        let optionParams = sentOption["params"] as? [String: Any]
        check(sentOption["method"] as? String == "session/set_config_option" && optionParams?["sessionId"] as? String == "fixture" && optionParams?["configId"] as? String == "reasoning_effort" && ((optionParams?["value"] as? [String: Any])?["value"] as? String) == "high", "configure uses session/set_config_option on the existing session, with a string value")
        let applied = try configured.receive(response(id(option), ["configOptions": [["id": "reasoning_effort", "currentValue": "high"], ["id": "model", "currentValue": "grok-4.7"]]]))
        check(applied == [.configured(["model": "grok-4.7", "reasoning_effort": "high"])] && configured.state == .ready && configured.sessionID == "fixture", "a successful option keeps the session ready and reports only what came back")
        let rejectedOption = try configured.setOption(configID: "model", value: "nope")
        check(try configured.receive(packet(["jsonrpc": "2.0", "id": id(rejectedOption), "error": ["code": -32602, "message": "rejected"]])) == [.configureRejected] && configured.state == .ready && configured.sessionID == "fixture", "a rejected option keeps the session id and stays ready")
        let expired = try configured.setOption(configID: "reasoning_effort", value: "low")
        check(try configured.receive(packet(["jsonrpc": "2.0", "id": id(expired), "error": ["code": -32002, "message": "gone"]])) == [.configureRejected] && configured.state == .ready && configured.sessionID == "fixture", "a configure that reports the session gone does not forget the session")
        // grok-builtin-tools-off-1: every way a tool check can fail to confirm, fails closed.
        let bad: [(String, [String: Any]?, Int?)] = [
            ("Grok's default agent", info(agent: "grok-build-plan", tools: 0), 0),
            ("Silkwire's profile but 24 tools (an allowlist Grok couldn't map)", info(tools: 24), 24),
            ("2 tools left (the MCP meta-tools)", info(tools: 2), 2),
            ("no agent name", info(agent: nil), 0),
            ("no tool count", info(tools: nil), nil),
            ("a count that is a boolean", info(tools: false), nil),
            ("a count that is text", info(tools: "0"), nil),
            ("another session's report", info(session: "other"), 0),
            ("a report with no session ID (regression: was accepted)", info(session: nil), 0),
            ("a report with an empty session ID", info(session: ""), 0),
            ("a report whose session ID is not text", info(session: 7), 0),
            ("a report whose session ID differs only in case", info(session: "FIXTURE"), 0),
            ("an error (a helper without the method)", nil, nil)]
        for (label, answer, expectedCount) in bad {
            var checked = GrokBuildRPC()
            _ = try connect(&checked)
            let opened = try checked.receive(response(id(checked.createSession(cwd: "/synthetic/project")), ["sessionId": "fixture"]))
            let reply = try answer.map { try response(id(sent(opened)), $0) } ?? packet(["jsonrpc": "2.0", "id": id(sent(opened)), "error": ["code": -32601, "message": "Method not found"]])
            expect(.builtInToolsNotOff, "tool check: \(label) is never ready") { _ = try checked.receive(reply) }
            check(checked.state == .failed && checked.sessionID == nil && checked.offeredToolCount == expectedCount && !checked.toolsConfirmedOff, "tool check: \(label) fails closed, keeps no session")
            expect(.invalidState, "tool check: \(label) takes no prompt") { _ = try checked.prompt("hello") }
        }
        check(GrokBuildChannel.sanitized(GrokBuildRPC.Failure.builtInToolsNotOff).localizedDescription == "Silkwire couldn't confirm that Grok Build's built-in tools are off, so it sent Grok nothing. Update Grok Build (1.0.104 or later), then reconnect Grok.", "the failure says nothing was sent and what to do")
        var control = GrokBuildRPC(requiredAgent: nil)
        _ = try connect(&control)
        check(try control.receive(response(id(control.createSession(cwd: "/synthetic/project")), ["sessionId": "fixture"])) == [.sessionReady("fixture")], "a LIVE control run (no required agent) is ready without a check")
        var bare = GrokBuildRPC()
        expect(.invalidState, "configure before a session is refused") { _ = try bare.setOption(configID: "model", value: "grok-4.7") }
        print(String(checks - failures) + "/" + String(checks) + " Grok ACP fixture checks passed")
        if failures > 0 { exit(1) }
    }
}
