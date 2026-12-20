import Foundation
import CoreFoundation

/// Offline-testable ACP protocol core. This type never starts a process, opens a
/// browser, reads credentials, runs tools, or changes a Project/room roster.
/// The managed process owner enforces its helper boundary as well as these wire
/// denials: refusing ACP requests alone cannot sandbox an agent's built-in tools.
struct GrokBuildRPC {
    enum State: Equatable {
        case idle, initializing, authenticating, connected, creatingSession
        case ready, replying, failed, closed
    }
    enum Failure: String, Error, Equatable {
        case invalidState, invalidMessage, unsupportedVersion, signInRequired
        case freshHelperRequired, providerRejected, providerRefused, providerCancelled, rateLimited, sessionExpired, helperExited, hardTimeout, emptyReply, unsupportedStop, outputLimit, timedOut, connectionClosed, ambiguousCompletion, runtimeToolRequested, unsupportedInput
        /// limits-1: one reply's text passed the per-reply size limit (GrokLimits.replyBytes).
        /// Silkwire ends that reply; it is not a broken connection.
        case replyTooLong
        /// grok-builtin-tools-off-1: the session Grok opened or resumed did not report Silkwire's
        /// agent profile with no built-in tool (or couldn't say). Nothing was sent to it.
        case builtInToolsNotOff
    }
    enum Event: Equatable {
        case send(Data)
        case sendPrompt(Data)
        case connected
        case sessionReady(String)
        case text(String)
        case progress
        case promptRejected(Failure, code: Int?, httpStatus: Int? = nil)
        case finishedID(String)
        case completed(String)
        case providerFailure(ProviderTurnFailure)
        case imageSupport(Bool)
        /// The helper advertised `sessionCapabilities.resume`: a new process can continue
        /// an existing session without replaying it.
        case resumeSupport(Bool)
        case resumeRefused
        /// `session/set_config_option` applied. Values are only what the helper reported back.
        case configured([String: String])
        /// The helper rejected the option. The session stays. Nothing was prompted.
        case configureRejected
        /// Live sessions, just before `.completed`: whether that prompt was promptId-fenced.
        case fenced(Bool)
        /// lean-briefing-1: the helper reported compacting this session's context (Grok 1.0.89
        /// carries auto_compact_started / auto_compact_completed / compaction_recorded updates).
        /// The session then no longer holds earlier turns word for word.
        case compacted
        /// grok-stay-connected (Dec 2): a built-in tool Grok reached for, and what Silkwire knows
        /// of it. `outcome` is one of `ToolOutcome`'s values. `name` comes only from the fixed
        /// lists below, never from arguments.
        case toolActivity(String, String)
        /// sidebar-usage-1: the answer to `x.ai/billing`, the plan reading Grok Build's own /usage
        /// shows. Asked on a connected helper with no session and no prompt.
        case billing(GrokPlanReading)
        /// The helper refused `x.ai/billing` (JSON-RPC error code). The helper stays up.
        case billingRefused(Int)
    }
    /// grok-stay-connected-2: every kind of tool notice and the path it takes. Each says only
    /// what Silkwire did or what the helper reported, never what a tool did.
    enum ToolOutcome {
        /// A tool_call with status pending (or none): nothing has run that Silkwire knows of.
        /// The reply continues.
        static let announced = "announced"
        /// A permission request answered with its own Reject option. Grok hasn't yet said what
        /// became of the call; "blocked" follows when it reports the call failed. The reply
        /// continues in the same session.
        static let refused = "refused"
        /// grok-builtin-tools-off-1: the call demonstrably never ran. Used only when (a) it was a
        /// client call (files, terminals), which only Silkwire could carry out and Silkwire
        /// answered with an error; or (b) Silkwire refused its permission and Grok then reported
        /// it failed, never in progress. Never from the session's tool check alone: a report of
        /// failure is not proof that the call never started (review fix, Dec 13). The reply
        /// continues.
        static let blocked = "blocked"
        /// A permission request that offered no Reject option, answered Cancelled. In ACP that
        /// cancels Grok's whole turn: the reply ends; the session is kept.
        static let cancelledTurn = "cancelled-turn"
        /// The helper reported the call failed, and Silkwire had neither refused nor denied it.
        /// It may have started first: Silkwire knows only that it reported failure, so it is never
        /// called blocked, even in a session whose tool check showed Grok offering no tool.
        static let failed = "failed"
        /// The helper reported the call in progress or completed, or a status Silkwire doesn't
        /// know, without Silkwire's approval. Silkwire stops the helper, which ends the reply;
        /// the next message starts a fresh session. Prefix of "ran:<status>".
        static let ranPrefix = "ran:"
        static let ranStatuses: Set<String> = ["in_progress", "completed"]
    }
    /// What Silkwire answers a tool Grok asks it for: a refusal, never a capability.
    static let toolRefusal = "Not available in Silkwire."
    /// The label for any name not on the fixed lists (a path, a command, arguments, a
    /// misspelling, nothing at all). Nothing else Grok sends is ever logged or shown as a name.
    static let unrecognizedTool = "unrecognized tool"
    /// Grok Build's built-in tools, as its own documentation lists them (grok 1.0.92 "Tools"
    /// table and its edit-tool aliases; grok 1.0.104's tool IDs and the names the model is shown,
    /// read offline from the installed CLI, Dec 13), so a warning can name the tool.
    static let knownTools: Set<String> = ["read_file", "hashline_read", "search_replace", "hashline_edit", "write", "grep", "grep_search", "hashline_grep",
                                          "list_dir", "run_terminal_cmd", "run_terminal_command", "bash", "web_search", "web_fetch", "todo_write",
                                          "task", "spawn_subagent", "get_task_output", "get_command_or_subagent_output", "wait_tasks",
                                          "wait_commands_or_subagents", "kill_task", "kill_command_or_subagent", "search_tool", "use_tool", "lsp",
                                          "image_gen", "image_edit", "video_gen", "ask_user_question", "enter_plan_mode", "exit_plan_mode",
                                          "monitor", "scheduler_create", "scheduler_list", "scheduler_delete"]
    /// ACP's tool kinds ("other" carries no information and is left out).
    static let knownKinds: Set<String> = ["read", "edit", "delete", "move", "search", "execute", "think", "fetch", "switch_mode"]
    /// ACP's client methods an agent can call (Silkwire advertises none of them).
    static let clientMethods: Set<String> = ["fs/read_text_file", "fs/write_text_file", "terminal/create", "terminal/output",
                                             "terminal/release", "terminal/wait_for_exit", "terminal/kill"]
    /// A tool's name for logs and the room: its title only when that is exactly one of Grok's
    /// built-in tool names, else its ACP kind when that is a known kind, else `fallback` (a name
    /// this function already produced), else "unrecognized tool".
    static func toolName(_ call: [String: Any]?, fallback: String? = nil) -> String {
        if let title = call?["title"] as? String, knownTools.contains(title) { return title }
        if let kind = call?["kind"] as? String, knownKinds.contains(kind) { return kind }
        return fallback ?? unrecognizedTool
    }
    /// A client method Grok called, for logs and the room: only from the fixed list.
    static func clientCallName(_ method: String) -> String { clientMethods.contains(method) ? method : unrecognizedTool }
    static func isCompactionUpdate(_ update: [String: Any]) -> Bool {
        (update["sessionUpdate"] as? String ?? "").localizedCaseInsensitiveContains("compact")
    }
    struct Image: Equatable { let mimeType: String; let data: Data }
    private enum Request { case initialize, authenticate, session, resume, toolCheck, prompt, configure, billing }
    /// grok-builtin-tools-off-1: Grok Build's own session report (the one its /session-info
    /// panel uses). Asked after every session/new and session/resume, before the session is ready.
    static let sessionInfoMethod = "_x.ai/session/info"
    /// The agent profile a session must report (GrokHelperConfiguration.agentProfileName); nil
    /// skips the check (a LIVE control run only).
    let requiredAgent: String?
    /// What the last tool check found: Grok's own count of tool definitions it offers the model.
    private(set) var offeredToolCount: Int?
    /// A session the tool check confirmed: Grok offers it no built-in tool. Tool calls reported
    /// in it cannot have reached a built-in tool, so a failed one was blocked.
    private(set) var toolsConfirmedOff = false
    private(set) var state: State = .idle
    private(set) var sessionID: String?
    private var pending: (id: String, kind: Request)?
    private var sequence = 0
    private var partial = Data()
    private var outputBytes = 0
    private var completedPrompt = false
    private let singlePrompt: Bool
    private var supportsImages = false
    /// Live sessions: the helper's own per-prompt ID (`_meta.promptId`) on every streamed
    /// update and on the prompt's response. A chunk carrying another prompt's ID, or a
    /// response naming another prompt, fails the turn: that is what keeps a late chunk
    /// from an earlier turn out of a later one in the same session.
    private var promptID: String?
    // After an error without a prompt ID, even the first tagged chunk could be late.
    // Hold subsequent text until a matching request's terminal response identifies it.
    private var needsTerminalID = false
    private var lastTurnRejected = false
    private var heldText: [String: String] = [:]
    private var unfencedChunks = false
    /// True when the last completed prompt proved every chunk and its response belong to
    /// one prompt. A live owner retires the process after an unfenced turn.
    private(set) var lastPromptFenced = false
    /// Prompt IDs this process has seen finish (bounded, newest kept).
    private var finishedPromptIDs: Set<String> = []
    /// Tool call IDs this process announced, with their names (updates often omit the title).
    private var toolCalls: [String: String] = [:]
    /// grok-stay-connected-2: tool calls Silkwire itself refused (permission answered Reject).
    /// The helper then reports them failed; that is the refusal's echo, not news.
    private var refusedCalls: Set<String> = []
    private var finishedOrder: [String] = []
    private(set) var lastFinishedID: String?
    mutating func restoreFinishedIDs(_ ids: [String]) { ids.forEach { rememberFinished($0) } }
    /// Late pieces of earlier prompts dropped during a later turn.
    private(set) var lateChunksDropped = 0
    private mutating func rememberFinished(_ id: String) {
        guard finishedPromptIDs.insert(id).inserted else { return }
        lastFinishedID = id
        finishedOrder.append(id)
        if finishedOrder.count > 512 {
            finishedPromptIDs.remove(finishedOrder.removeFirst())
            needsTerminalID = true
        }
    }
    let lineLimit: Int
    let replyLimit: Int
    let inputLimit: Int

    init(lineLimit: Int = 1_048_576, replyLimit: Int = 1_048_576, singlePrompt: Bool = false, inputLimit: Int? = nil, requiredAgent: String? = GrokHelperConfiguration.agentProfileName) {
        self.requiredAgent = requiredAgent
        self.lineLimit = max(1, lineLimit)
        self.replyLimit = max(1, replyLimit)
        self.singlePrompt = singlePrompt
        self.inputLimit = max(1, inputLimit ?? lineLimit)
    }

    /// The connection checkpoint performs no inference and creates no session.
    mutating func start() throws -> Data {
        guard state == .idle else { throw Failure.invalidState }
        let packet = try request(.initialize, method: "initialize", params: [
            "protocolVersion": 1,
            "clientCapabilities": [:] as [String: Any]
        ])
        state = .initializing
        return packet
    }

    /// Called only for an explicitly chosen teammate/conversation, not on login.
    mutating func createSession(cwd: String) throws -> Data {
        guard state == .connected, cwd.hasPrefix("/"), !cwd.contains("\0") else { throw Failure.invalidState }
        let packet = try request(.session, method: "session/new", params: ["cwd": cwd, "mcpServers": [] as [String]])
        state = .creatingSession
        return packet
    }
    /// A new process continues this room's existing session (ACP `session/resume`, no
    /// history replay). Only a live owner calls it, with the ID its own session/new returned.
    mutating func resumeSession(_ id: String, cwd: String) throws -> Data {
        guard !singlePrompt, state == .connected, !id.isEmpty, id.utf8.count <= 1024, cwd.hasPrefix("/"), !cwd.contains("\0") else { throw Failure.invalidState }
        let packet = try request(.resume, method: "session/resume", params: ["sessionId": id, "cwd": cwd, "mcpServers": [] as [String]])
        sessionID = id
        state = .creatingSession
        return packet
    }

    /// Changes one option on the session that already exists. Does not open a session.
    /// State stays `.ready` so a rejected option cannot forget the session id.
    mutating func setOption(configID: String, value: String) throws -> Data {
        guard state == .ready, pending == nil, let sessionID,
              !configID.isEmpty, configID.utf8.count <= 128,
              !value.isEmpty, value.utf8.count <= 256, !value.contains("\0"), !value.contains("\n") else { throw Failure.invalidState }
        return try request(.configure, method: "session/set_config_option", params: GrokSessionPlan.configParams(sessionID: sessionID, configID: configID, value: value))
    }

    /// sidebar-usage-1: the plan's usage, by Grok Build's `x.ai/billing` extension request (the one
    /// its /usage panel uses). Needs only a connected helper: no session/new, no prompt, nothing
    /// sent to a model. The state is unchanged, so a refusal leaves the helper as it was.
    mutating func billing() throws -> Data {
        guard state == .connected || state == .ready, pending == nil else { throw Failure.invalidState }
        return try request(.billing, method: GrokPlanUsage.billingMethod, params: [:])
    }

    /// The caller supplies an actual user turn; no automatic readiness prompt.
    mutating func prompt(_ text: String, images: [Image] = []) throws -> Data {
        guard state == .ready, !(singlePrompt && completedPrompt), let sessionID, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalidState }
        guard images.isEmpty || supportsImages else { throw Failure.unsupportedInput }
        guard text.utf8.count <= inputLimit / 2, images.count <= 6,
              images.reduce(0, { $0 + $1.data.count }) <= inputLimit / 2,
              images.allSatisfy({ ["image/png", "image/jpeg", "image/webp"].contains($0.mimeType) }) else { throw Failure.outputLimit }
        let content: [[String: Any]] = [["type": "text", "text": text]] + images.map { ["type": "image", "mimeType": $0.mimeType, "data": $0.data.base64EncodedString()] }
        let packet = try request(.prompt, method: "session/prompt", params: [
            "sessionId": sessionID, "prompt": content
        ])
        state = .replying
        lastFinishedID = nil
        outputBytes = 0; heldText.removeAll()
        promptID = nil; unfencedChunks = false; lastPromptFenced = false
        return packet
    }

    /// Closing is terminal. The process owner must close/terminate its child as
    /// well; a new instance is required for Retry so late events cannot leak in.
    mutating func cancel() throws -> Data? {
        let packet: Data?
        if state == .replying, let sessionID {
            packet = try encode(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": sessionID]])
        } else { packet = nil }
        close()
        return packet
    }
    mutating func close() {
        state = .closed; pending = nil; sessionID = nil; partial.removeAll()
    }
    mutating func timedOut() throws {
        guard state != .closed && state != .failed else { return }
        try fail(.timedOut)
    }
    mutating func endOfFile() throws {
        guard state != .closed && state != .failed else { return }
        try fail(.connectionClosed)
    }
    /// A single-prompt owner joins ordered decoding after the child exits. An
    /// unterminated JSON tail or missing completion must not become success.
    mutating func finishCompletedStream() throws {
        guard partial.allSatisfy({ [9, 13, 32].contains($0) }) else { try fail(.invalidMessage) }
        guard singlePrompt, completedPrompt, state == .ready else { try fail(.connectionClosed) }
    }

    /// NDJSON byte framing preserves UTF-8 split across reads and bounds both
    /// complete lines and unterminated data. Never surface raw JSON diagnostics.
    mutating func receive(_ chunk: Data) throws -> [Event] {
        guard state != .closed && state != .failed else { return [] }
        var events: [Event] = []
        for byte in chunk {
            if byte == 10 {
                let line = partial
                partial.removeAll(keepingCapacity: true)
                if line.isEmpty { continue }
                guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { try fail(.invalidMessage) }
                events += try receiveMessage(object)
            } else {
                guard partial.count < lineLimit else { try fail(.outputLimit) }
                partial.append(byte)
            }
        }
        return events
    }

    private mutating func receiveMessage(_ message: [String: Any]) throws -> [Event] {
        guard message["jsonrpc"] as? String == "2.0" else { try fail(.invalidMessage) }
        if let method = message["method"] as? String {
            // All agent-to-client requests are denied, regardless of advertised
            // capabilities, session, method, or whether a prompt is in flight.
            if let id = message["id"], !(id is NSNull) {
                guard id is String || id is NSNumber else { try fail(.invalidMessage) }
                if method == "session/request_permission" {
                    // grok-stay-connected: refuse the tool with the helper's own reject option, a
                    // normal tool error that leaves his turn running. "cancelled" means the whole
                    // prompt was cancelled (ACP), and the real helper ended his turn on it; it is
                    // kept only for a request that offers no reject option, and then reported as
                    // cancelling his turn (grok-stay-connected-2), never as a refusal.
                    let params = message["params"] as? [String: Any]
                    let options = params?["options"] as? [[String: Any]] ?? []
                    let reject = options.first { $0["kind"] as? String == "reject_once" } ?? options.first { $0["kind"] as? String == "reject_always" }
                    let outcome: [String: Any] = (reject?["optionId"] as? String).map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]
                    let call = params?["toolCall"] as? [String: Any]
                    let name = Self.toolName(call, fallback: (call?["toolCallId"] as? String).flatMap { toolCalls[$0] })
                    if reject != nil, let callID = call?["toolCallId"] as? String, !callID.isEmpty {
                        if refusedCalls.count >= 256 { refusedCalls.removeAll() }; refusedCalls.insert(callID)
                    }
                    return [.send(try encode(["jsonrpc": "2.0", "id": id, "result": ["outcome": outcome]])),
                            .toolActivity(name, reject == nil ? ToolOutcome.cancelledTurn : ToolOutcome.refused)]
                }
                // Files, terminals and anything else Grok asks the client for: a JSON-RPC error he
                // receives as a failed tool call. Silkwire advertises none of these.
                // Only Silkwire could carry these out, and it answered with an error: blocked.
                let name = Self.clientCallName(method)
                return [.send(try encode(["jsonrpc": "2.0", "id": id,
                    "error": ["code": -32601, "message": Self.toolRefusal]])), .toolActivity(name, ToolOutcome.blocked)]
            }
            if method == "session/update", sessionID != nil,
               let params = message["params"] as? [String: Any], params["sessionId"] as? String == sessionID,
               let update = params["update"] as? [String: Any] {
                if ["tool_call", "tool_call_update"].contains(update["sessionUpdate"] as? String ?? "") { return toolUpdate(update) }
                if Self.isCompactionUpdate(update) { return state == .replying ? [.compacted, .progress] : [.compacted] }
                if singlePrompt, completedPrompt, update["sessionUpdate"] as? String == "agent_message_chunk" { try fail(.ambiguousCompletion) }
                // Late text after a rejection can be discarded. Unexpected text after
                // a successful reply makes that completion ambiguous.
                if !singlePrompt, state != .replying, update["sessionUpdate"] as? String == "agent_message_chunk" {
                    let id = (params["_meta"] as? [String: Any])?["promptId"] as? String
                    if lastTurnRejected && (needsTerminalID || id.map(finishedPromptIDs.contains) == true) { return [] }
                    try fail(.ambiguousCompletion)
                }
                if !singlePrompt, state == .replying {
                    // The ID is checked BEFORE any text is returned (shown or saved). An ID this
                    // process already saw finish is a late piece of that earlier prompt: it is
                    // dropped and this turn carries on. The first other ID (thought chunks carry
                    // it too, usually before any text) becomes this turn's; a second fails it.
                    let isText = update["sessionUpdate"] as? String == "agent_message_chunk"
                    if let id = (params["_meta"] as? [String: Any])?["promptId"] as? String, !id.isEmpty {
                        guard id.utf8.count <= 1024 else { try fail(.invalidMessage) }
                        if finishedPromptIDs.contains(id) { if isText { lateChunksDropped += 1 }; return [] }
                        if !needsTerminalID {
                            if promptID == nil { promptID = id } else if promptID != id { try fail(.ambiguousCompletion) }
                        }
                    } else if isText && !needsTerminalID {
                        // Without an ID a piece can't be attributed. Once this process has
                        // reported IDs, a missing one fails the turn; before that (first turn in
                        // this process) nothing late can exist, so it is accepted unfenced.
                        if !finishedPromptIDs.isEmpty { try fail(.ambiguousCompletion) }
                        unfencedChunks = true
                    }
                    switch update["sessionUpdate"] as? String {
                    case "auto_compact_started", "auto_compact_completed", "compaction_checkpoint":
                        return [.progress]
                    case "agent_thought_chunk":
                        if let id = (params["_meta"] as? [String: Any])?["promptId"] as? String, !id.isEmpty, (needsTerminalID || id == promptID),
                           let content = update["content"] as? [String: Any], !(content["text"] as? String ?? "").isEmpty { return [.progress] }
                    default: break
                    }
                }
            }
            guard method == "session/update", state == .replying,
                  let params = message["params"] as? [String: Any], params["sessionId"] as? String == sessionID,
                  let update = params["update"] as? [String: Any],
                  update["sessionUpdate"] as? String == "agent_message_chunk" else { return [] }
            guard let content = update["content"] as? [String: Any], content["type"] as? String == "text",
                  let text = content["text"] as? String else { return [] }
            guard text.utf8.count <= replyLimit - outputBytes else { try fail(.replyTooLong) }
            outputBytes += text.utf8.count
            if needsTerminalID {
                guard !text.isEmpty else { return [] }
                guard let id = (params["_meta"] as? [String: Any])?["promptId"] as? String, !id.isEmpty else {
                    unfencedChunks = true; return []
                }
                heldText[id, default: ""] += text
                return [.progress]
            }
            return text.isEmpty ? [] : [.text(text)]
        }
        guard let id = message["id"] as? String, let waiting = pending, waiting.id == id else { return [] }
        // A refused resume is not a broken connection: the session is gone (expired or
        // removed by the helper), so the owner opens a new one and sends a full catch-up.
        if let raw = message["error"] {
            guard let error = raw as? [String: Any], let code = error["code"] as? Int else { try fail(.invalidMessage) }
            let detail = error["data"] as? [String: Any]
            let status = detail?["status"] as? Int ?? code
            let reason = detail?["code"] as? String
            if ["transport_closed", "connection_closed"].contains(reason) { try fail(.connectionClosed) }
            // A refused usage read is just that: no reading. The helper and any session stay.
            if waiting.kind == .billing { pending = nil; return [.billingRefused(code)] }
            // No report, no session: Silkwire can't confirm the built-in tools are off.
            if waiting.kind == .toolCheck { try fail(.builtInToolsNotOff) }
            if code == -32002 || ["session_expired", "session_not_found", "session_closed", "session_dead"].contains(reason) {
                if waiting.kind == .resume { pending = nil; sessionID = nil; state = .connected; return [.resumeRefused] }
                if waiting.kind == .configure { pending = nil; state = .ready; return [.configureRejected] }
                try fail(.sessionExpired)
            }
            let failure: Failure
            if status == 429 || reason == "rate_limit_exceeded" { failure = .rateLimited }
            else if status == 401 || code == -32000 || waiting.kind == .authenticate { failure = .signInRequired }
            else if reason == "refusal" || reason == "content_policy_violation" { failure = .providerRefused }
            else { failure = .providerRejected }
            if waiting.kind == .configure { pending = nil; state = .ready; return [.configureRejected] }
            guard !singlePrompt, waiting.kind == .prompt else { try fail(failure) }
            let meta = detail?["_meta"] as? [String: Any] ?? error["_meta"] as? [String: Any]
            return try endLivePrompt(answered: meta?["promptId"] as? String,
                                     outcome: .promptRejected(failure, code: code, httpStatus: detail?["status"] as? Int))
        }
        if waiting.kind == .billing { pending = nil; return [.billing(GrokPlanUsage.reading(message["result"]))] }
        guard let result = message["result"] as? [String: Any] else { try fail(.invalidMessage) }
        pending = nil
        switch waiting.kind {
        case .initialize:
            guard let version = result["protocolVersion"] as? NSNumber,
                  CFGetTypeID(version) != CFBooleanGetTypeID(), version.intValue == 1, version.doubleValue == 1 else { try fail(.unsupportedVersion) }
            let methods = result["authMethods"] as? [[String: Any]] ?? []
            let promptCapabilities = (result["agentCapabilities"] as? [String: Any])?["promptCapabilities"] as? [String: Any]
            if let value = promptCapabilities?["image"] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() { supportsImages = value.boolValue }
            let resumable = ((result["agentCapabilities"] as? [String: Any])?["sessionCapabilities"] as? [String: Any])?["resume"] is [String: Any]
            guard methods.contains(where: { $0["id"] as? String == "cached_token" }) else { try fail(.signInRequired) }
            let packet = try request(.authenticate, method: "authenticate", params: [
                "methodId": "cached_token", "_meta": ["headless": true]
            ])
            state = .authenticating
            return [.send(packet), .imageSupport(supportsImages), .resumeSupport(resumable)]
        case .authenticate:
            state = .connected
            return [.connected]
        case .session:
            guard let id = result["sessionId"] as? String, !id.isEmpty, id.utf8.count <= 1024 else { try fail(.invalidMessage) }
            finishedPromptIDs.removeAll(); finishedOrder.removeAll(); lastFinishedID = nil
            sessionID = id
            return try checkTools(id)
        case .resume:
            guard let id = sessionID else { try fail(.invalidState) }
            return try checkTools(id)
        case .toolCheck:
            guard let id = sessionID else { try fail(.invalidState) }
            // Grok 1.0.104 answers {"result": {"sessionId", "agentName", "context": {"toolDefinitionsCount", …}}}.
            let info = result["result"] as? [String: Any] ?? result
            let count = (info["context"] as? [String: Any])?["toolDefinitionsCount"] as? NSNumber
            // The report must name this exact session: one with no session ID, or another
            // session's, proves nothing about this one, so nothing is sent (review fix, Dec 13).
            // Session IDs are opaque. Swift String equality also accepts different
            // Unicode spellings of the same text, so compare the decoded UTF-8 bytes.
            guard let reported = info["sessionId"] as? String, reported.utf8.elementsEqual(id.utf8),
                  info["agentName"] as? String == requiredAgent,
                  let count, CFGetTypeID(count) != CFBooleanGetTypeID(), count.doubleValue == 0 else {
                offeredToolCount = count.flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.intValue }
                try fail(.builtInToolsNotOff)
            }
            offeredToolCount = 0; toolsConfirmedOff = true
            state = .ready
            return [.sessionReady(id)]
        case .configure:
            state = .ready
            return [.configured(GrokSessionPlan.currentValues(result))]
        case .billing:
            return []   // answered above, before the result shape is checked
        case .prompt:
            guard let stop = result["stopReason"] as? String, !stop.isEmpty, stop.utf8.count <= 128 else { try fail(.invalidMessage) }
            if !singlePrompt {
                let outcome: Event
                switch stop {
                case "end_turn": outcome = .completed(stop)
                case "refusal", "refused": outcome = .promptRejected(.providerRefused, code: nil)
                case "cancelled": outcome = .promptRejected(.providerCancelled, code: nil)
                default: outcome = .promptRejected(.unsupportedStop, code: nil)
                }
                return try endLivePrompt(answered: (result["_meta"] as? [String: Any])?["promptId"] as? String, outcome: outcome)
            }
            state = .ready; completedPrompt = true
            return [.completed(stop)]
        }
    }

    /// grok-builtin-tools-off-1: the session exists but is not ready until Grok reports it has
    /// Silkwire's agent profile and offers no tool. Without a required agent (LIVE control run
    /// only) it is ready at once, as before.
    private mutating func checkTools(_ id: String) throws -> [Event] {
        toolsConfirmedOff = false; offeredToolCount = nil
        guard requiredAgent != nil else { state = .ready; return [.sessionReady(id)] }
        return [.send(try request(.toolCheck, method: Self.sessionInfoMethod, params: ["sessionId": id]))]
    }

    /// grok-stay-connected: a tool announcement is not a tool run. Grok announces a call
    /// (pending), may ask permission (refused above), then reports its status. A call reported
    /// in_progress or completed (or with a status Silkwire doesn't know) went ahead without
    /// Silkwire's approval: this process stops decoding and the owner stops the helper, which
    /// ends the reply. What the tool did before then is not known here.
    private mutating func toolUpdate(_ update: [String: Any]) -> [Event] {
        let id = update["toolCallId"] as? String ?? ""
        let known = toolCalls[id]
        let name = Self.toolName(update, fallback: known)
        if !id.isEmpty, known == nil { if toolCalls.count >= 256 { toolCalls.removeAll() }; toolCalls[id] = name }
        switch update["status"] as? String {
        case nil, "pending":
            return known == nil ? [.toolActivity(name, ToolOutcome.announced)] + (state == .replying ? [.progress] : []) : []
        case "failed":
            // Refused by Silkwire, then reported failed and never in progress: blocked. Anything
            // else is only what the helper reported (failed), whatever the session's tool check
            // said: a reported failure is not proof the call never started.
            let refused = refusedCalls.remove(id) != nil
            return [.toolActivity(name, refused ? ToolOutcome.blocked : ToolOutcome.failed)] + (state == .replying ? [.progress] : [])
        case let status:
            // in_progress, completed, or a status this build doesn't know (never echoed).
            state = .failed; pending = nil; sessionID = nil; partial.removeAll()
            let reported = status.flatMap { ToolOutcome.ranStatuses.contains($0) ? $0 : nil } ?? "unrecognized"
            return [.toolActivity(name, ToolOutcome.ranPrefix + reported)]
        }
    }

    private mutating func endLivePrompt(answered: String?, outcome: Event) throws -> [Event] {
        if let answered {
            guard !answered.isEmpty, answered.utf8.count <= 1024, !finishedPromptIDs.contains(answered),
                  promptID == nil || answered == promptID else { try fail(.ambiguousCompletion) }
        }
        var events: [Event] = []
        if needsTerminalID {
            if case .completed = outcome, unfencedChunks { try fail(.ambiguousCompletion) }
            if let answered, let confirmed = heldText[answered] { events.append(.text(confirmed)) }
            else if case .completed = outcome, outputBytes > 0 { try fail(.ambiguousCompletion) }
        }
        heldText.removeAll()
        if let finished = answered ?? promptID { rememberFinished(finished) }
        else { needsTerminalID = true }
        if case .promptRejected = outcome { lastTurnRejected = true }
        else { lastTurnRejected = false }
        lastPromptFenced = answered != nil && !unfencedChunks
        pending = nil; state = .ready; completedPrompt = true
        if let finished = lastFinishedID { events.append(.finishedID(finished)) }
        return events + [.fenced(lastPromptFenced), outcome]
    }

    private mutating func request(_ kind: Request, method: String, params: [String: Any]) throws -> Data {
        guard pending == nil else { throw Failure.invalidState }
        sequence += 1
        let id = "silkwire-grok-\(sequence)"
        let data = try encode(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        pending = (id, kind)
        return data
    }
    private func encode(_ object: [String: Any]) throws -> Data {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), data.count <= inputLimit else { throw Failure.outputLimit }
        return data + Data([10])
    }
    private mutating func fail(_ error: Failure) throws -> Never {
        state = .failed; pending = nil; sessionID = nil; partial.removeAll()
        throw error
    }
}
