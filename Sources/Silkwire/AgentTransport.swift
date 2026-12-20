import Foundation

// App-owned provider boundary. External runtimes remain external integrations.
enum NativeAgentRole { case conversation, builder }
enum NativeAgentEvent {
    case identity(ProviderIdentity)
    case activity(String)
    case delta(String)
    case replace(String)
    case finished(status: String, message: String?)
    case providerFailure(ProviderTurnFailure)
    case disconnected(message: String, uncertain: Bool)
    case recovery(requestID: String, status: String, text: String?)
    /// An event the transport ties to one exact request. The room gives it only to that
    /// request's own attempt; once that attempt has ended, it is ignored, never handed to a
    /// newer attempt (eve-reply-wait-1).
    indirect case attributed(requestID: String, NativeAgentEvent)
}
@MainActor protocol NativeAgentTransport: AnyObject {
    var eventHandler: ((NativeAgentEvent) -> Void)? { get set }
    var identity: ProviderIdentity? { get }
    /// True only when send(capabilities:) reaches the model outside the prompt text, on every
    /// send. The room then leaves that text out of the prompt instead of sending it twice.
    var deliversCapabilities: Bool { get }
    /// Stateless helpers require authoritative turn context on host continuations,
    /// instead of relying on a provider session to remember the original task.
    var requiresFreshTurnContext: Bool { get }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws
    /// Applies model, effort and speed on the session that already exists. An empty setting
    /// clears a previous Fast choice. It does not close the room or start a new session.
    func prepareTurn(_ setting: RoomTeammateSetting) async throws
    func stop() async throws
    func stopPrevious() async throws
    func close()
    func connectionDetail() async throws -> ConnectionDetail
    /// Sign-in status without plan, settings or model requests during setup.
    func accountDetail() async throws -> ConnectionDetail
    /// The sidebar's own usage read (sidebar-usage-1): the account and its plan meters, without
    /// a chat prompt. Most transports already read meters in their connection check; Grok reads
    /// its plan with Grok Build's `x.ai/billing` request instead (no session, no prompt).
    func usageDetail() async throws -> ConnectionDetail
    /// True when the room, not the transport, decides how long to wait for this teammate's
    /// next message (ReplyWait). The transport then never closes a reply on a timer of its own.
    var roomTimesReplies: Bool { get }
    /// Why the latest message didn't go or wasn't confirmed, for the reply to say (eve-busy-1).
    var sendProblem: TeammateSendProblem? { get }
}
extension NativeAgentTransport { func accountDetail() async throws -> ConnectionDetail { try await connectionDetail() } }
extension NativeAgentTransport { var roomTimesReplies: Bool { false } }
extension NativeAgentTransport { var sendProblem: TeammateSendProblem? { nil } }
extension NativeAgentTransport { func usageDetail() async throws -> ConnectionDetail { try await connectionDetail() } }
// A transport that doesn't declare delivery keeps the full text in its prompt.
extension NativeAgentTransport { var deliversCapabilities: Bool { false } }
extension NativeAgentTransport { func prepareTurn(_ setting: RoomTeammateSetting) async throws {} }
extension NativeAgentTransport { var requiresFreshTurnContext: Bool { false } }
struct NativeProcessResult {
    var exitCode: Int32
    var stdout: String
    var stderr: String
    var truncated: Bool
}
struct NativeProjectFolderGrant: Sendable {
    var id: String
    var name: String
    var root: URL
}
struct NativeBuildArtifact: Sendable {
    var id: String
    var text: String
    /// Transcript state of the receipt entry (streaming, completed, failed, interrupted, unconfirmed).
    var state = ""
}
struct NativeProjectReadRequest: Sendable {
    var action: String
    var folderID: String?
    var path: String = ""
    var startLine = 1
    var lineCount = 100
    var artifactID: String?
    var query: String?
    var depth = 3
    var pageID: String?
    var featureMutation: FeatureMutation?
    var memoryReplace: MemoryReplacementRequest?
    var alexandriaWrite: AlexandriaWriteRequest?
}
func nativeJSON(_ value: Any) throws -> String {
    String(data: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]), encoding: .utf8) ?? ""
}
func nativeEncoded<T: Encodable>(_ value: T) throws -> [String: Any] {
    (try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))) as? [String: Any] ?? [:]
}
func nativeFailure(_ text: String) -> NSError { NSError(domain: "Silkwire", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
/// A refusal of the input itself (too large, empty, malformed) before anything left the Mac.
/// The teammate's connection is unaffected, so the room must not mark them disconnected.
func nativeInputRefusal(_ text: String) -> NSError { NSError(domain: "Silkwire.InputRefusal", code: 2, userInfo: [NSLocalizedDescriptionKey: text]) }
func isNativeInputRefusal(_ error: Error) -> Bool { (error as NSError).domain == "Silkwire.InputRefusal" }
