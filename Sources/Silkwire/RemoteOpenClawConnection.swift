import Foundation

/// Non-secret, immutable endpoint binding. A different host/user/key is a new
/// connection, so an existing device token can never migrate to another Gateway.
struct RemoteOpenClawConnection: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var host: String
    var user: String
    var localPort: Int
    var privateKeyPath: String
    var knownHostsPath: String
    var personalEndpoint: String? = nil
    var agent: String { "remote-" + id.uuidString.lowercased() }
    var binding: String { [id.uuidString.lowercased(), host, user, String(localPort), privateKeyPath, knownHostsPath].joined(separator: "|") }
    var plan: RemoteOpenClawPlan { get throws { try RemoteOpenClawPlan(connectionID: id, host: host, user: user, localPort: localPort) } }
    var endpoint: URL { get throws {
        if let personalEndpoint { return try RemoteOpenClawPersonalEndpoint(personalEndpoint).url }
        return try plan.endpoint
    } }
    func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 40,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !["eve", "claude", "codex", "jason", "silkwire", "builder"].contains(name.lowercased()) else { throw nativeFailure("Choose a distinct remote teammate name (up to 40 characters).") }
        if personalEndpoint == nil { _ = try plan.sshArguments(privateKeyPath: privateKeyPath, knownHostsPath: knownHostsPath) }
        if let personalEndpoint {
            guard try RemoteOpenClawPersonalEndpoint(personalEndpoint).url.absoluteString == personalEndpoint else {
                throw nativeFailure("Personal sign-in address must be canonical.")
            }
        }
    }
}

/// Catalog contains no credentials and is loaded only from the private library.
/// UI and transport instances consume the same records; adding a second remote
/// teammate needs only another Connections record, never a provider code branch.
enum RemoteOpenClawCatalog {
    private static let lock = NSLock()
    private static var snapshot: [RemoteOpenClawConnection] = []
    static var records: [RemoteOpenClawConnection] {
        get { lock.lock(); defer { lock.unlock() }; return snapshot }
        set { lock.lock(); defer { lock.unlock() }; snapshot = newValue }
    }
    static func validate(_ records: [RemoteOpenClawConnection]) throws {
        guard Set(records.map(\.id)).count == records.count,
              Set(records.filter { $0.personalEndpoint == nil }.map(\.localPort)).count == records.filter({ $0.personalEndpoint == nil }).count,
              Set(records.map { $0.name.lowercased() }).count == records.count else { throw nativeFailure("Each remote connection needs its own name, ID and local port.") }
        try records.forEach { try $0.validate() }
    }
    static func load(from library: URL) throws {
        let url = library.appendingPathComponent("remote-openclaw-connections.json")
        guard FileManager.default.fileExists(atPath: url.path) else { records = []; return }
        guard url.resolvingSymlinksInPath().path == url.path else { throw nativeFailure("Connections file must not be a symlink.") }
        let value: [RemoteOpenClawConnection]
        do { value = try JSONDecoder().decode([RemoteOpenClawConnection].self, from: Data(contentsOf: url)) }
        catch { throw nativeFailure("Remote Connections settings could not be read.") }
        try validate(value); records = value
    }
    static func add(_ value: RemoteOpenClawConnection, to library: URL) throws {
        // The one name check every teammate uses (teammate-names-1): no other teammate's current
        // or earlier name, the person's own name, or Silkwire's.
        if let problem = ConversationStore.checkSeatName(value.name, for: value.agent).problem { throw nativeFailure(problem) }
        let updated = records + [value]; try validate(updated)
        let url = library.appendingPathComponent("remote-openclaw-connections.json")
        guard url.resolvingSymlinksInPath().path == url.path else { throw nativeFailure("Connections file must not be a symlink.") }
        try JSONEncoder().encode(updated).write(to: url, options: .atomic)
        records = updated
    }
    /// Drops one connection record from this Mac's library (Jason's Remove button).
    static func remove(id: UUID, from library: URL) throws {
        let updated = records.filter { $0.id != id }
        guard updated.count < records.count else { throw nativeFailure("Connection not found.") }
        let url = library.appendingPathComponent("remote-openclaw-connections.json")
        guard url.resolvingSymlinksInPath().path == url.path else { throw nativeFailure("Connections file must not be a symlink.") }
        try JSONEncoder().encode(updated).write(to: url, options: .atomic)
        records = updated
    }
    static func enablePersonalSignIn(id: UUID, endpoint: String, in library: URL) throws {
        var updated = records
        guard let index = updated.firstIndex(where: { $0.id == id }) else { throw nativeFailure("Connection not found.") }
        let canonical = try RemoteOpenClawPersonalEndpoint(endpoint).url.absoluteString
        guard updated[index].personalEndpoint == nil || updated[index].personalEndpoint == canonical else {
            throw nativeFailure("This connection is bound to another Serve address. Create a separate connection for another Gateway.")
        }
        updated[index].personalEndpoint = canonical
        try validate(updated)
        let url = library.appendingPathComponent("remote-openclaw-connections.json")
        guard url.resolvingSymlinksInPath().path == url.path else { throw nativeFailure("Connections file must not be a symlink.") }
        try JSONEncoder().encode(updated).write(to: url, options: .atomic)
        records = updated
    }
}

/// Evidence from this process's authorized credential read. Looking at this value never opens Keychain.
enum RemoteSavedSignIn: String, Codable {
    case unchecked, missing, needsApproval, saved

    var label: String {
        switch self {
        case .unchecked: return "Saved sign-in has not been checked"
        case .missing: return "No saved sign-in"
        case .needsApproval: return "Saved sign-in needs macOS approval"
        case .saved: return "Saved sign-in available"
        }
    }
}

@MainActor final class RemoteOpenClawRuntime {
    let connection: RemoteOpenClawConnection
    let privateTest: Bool
    let tunnel: any OpenClawTunnel
    private(set) var savedSignIn = RemoteSavedSignIn.unchecked
    private(set) var authorized = false
    private var gatewayToken: String?
    private var credentials: OpenClawCredentials?
    private var leases = Set<UUID>()
    private var generation = UUID()
    private var suppliedStore: (any OpenClawCredentialStore)?
    private lazy var keychain = OpenClawKeychainStore(connectionID: connection.id, privateTest: privateTest, authorized: { [weak self] in self?.authorized == true })
    private var store: any OpenClawCredentialStore { suppliedStore ?? keychain }
    private(set) var grantedScopes: [String] = []
    private(set) var verifiedProfileName: String?
    var personalSignIn: Bool { connection.personalEndpoint != nil }
    var expectedProfileID: String? { personalSignIn ? credentials?.personalProfileID : nil }
    var hasSavedDeviceCredential: Bool { credentials?.deviceToken != nil }
    init(connection: RemoteOpenClawConnection, tunnel: (any OpenClawTunnel)? = nil, store: (any OpenClawCredentialStore)? = nil, privateTest: Bool = WorkspaceEnvironment.current.remoteTest) throws {
        try connection.validate(); self.connection = connection; self.privateTest = privateTest
        self.tunnel = try tunnel ?? (connection.personalEndpoint != nil ? PersonalOnlyTunnel() : RemoteOpenClawTunnel(plan: connection.plan, privateKeyPath: connection.privateKeyPath, knownHostsPath: connection.knownHostsPath))
        suppliedStore = store
    }
    func authorize(gatewayToken: String?) {
        authorized = true
        if personalSignIn { self.gatewayToken = nil; return }
        // A blank pairing retry keeps the approved in-memory token. Locking the
        // connection, quitting, or successful pairing clears it; it is never saved.
        if let supplied = gatewayToken?.trimmingCharacters(in: .whitespacesAndNewlines), !supplied.isEmpty {
            self.gatewayToken = supplied
        }
    }
    func revoke() {
        authorized = false; gatewayToken = nil; credentials = nil; savedSignIn = .unchecked; leases.removeAll(); grantedScopes = []; verifiedProfileName = nil; generation = UUID(); tunnel.stop()
    }
    func prepare(owner: UUID) async throws -> (OpenClawDeviceIdentity, String) {
        guard authorized else { throw nativeFailure("Approve this teammate’s connection and Keychain access in Settings > Teammates.") }
        verifiedProfileName = nil; grantedScopes = []
        let token = generation
        if credentials == nil {
            let stored: OpenClawCredentials?
            savedSignIn = .unchecked
            do { stored = try store.load() }
            catch OpenClawCredentialReadError.approvalRequired {
                savedSignIn = .needsApproval
                throw OpenClawCredentialReadError.approvalRequired
            }
            if let saved = stored {
                guard saved.binding == connection.binding,
                      saved.deviceToken == nil || saved.scopes == OpenClawDeviceIdentity.scopes,
                      (saved.personalEndpoint == nil) == (saved.personalProfileID == nil),
                      saved.personalEndpoint == nil || saved.personalEndpoint == connection.personalEndpoint else { throw nativeFailure("connect: CREDENTIAL_BINDING_MISMATCH. No token was used.") }
                credentials = saved
                let paired = personalSignIn ? saved.personalProfileID != nil : saved.deviceToken != nil
                savedSignIn = paired ? .saved : .missing
            } else {
                savedSignIn = .missing
                guard personalSignIn || gatewayToken != nil else {
                    throw nativeFailure("No saved sign-in. GATEWAY_TOKEN_REQUIRED. Enter the first-pairing Gateway token in Teammates.")
                }
                let identity = try OpenClawDeviceIdentity()
                let saved = OpenClawCredentials(binding: connection.binding, privateKey: identity.key.rawRepresentation)
                try store.save(saved); credentials = saved
            }
        }
        guard let credentials else { throw nativeFailure("connect: DEVICE_IDENTITY_UNREADABLE.") }
        let secret = personalSignIn ? "" : credentials.deviceToken ?? gatewayToken ?? ""
        guard personalSignIn || !secret.isEmpty else {
            throw nativeFailure("No saved sign-in. GATEWAY_TOKEN_REQUIRED. Enter the first-pairing Gateway token in Teammates.")
        }
        let identity: OpenClawDeviceIdentity
        do { identity = try OpenClawDeviceIdentity(raw: credentials.privateKey) }
        catch { throw nativeFailure("connect: DEVICE_IDENTITY_UNREADABLE. The saved identity was not replaced.") }
        leases.insert(owner)
        do { if !personalSignIn { try await tunnel.start() } }
        catch { release(owner: owner); throw error }
        guard authorized, generation == token, leases.contains(owner), !Task.isCancelled else {
            release(owner: owner); throw nativeFailure("connect: CANCELLED.")
        }
        return (identity, secret)
    }
    func accept(_ hello: [String: Any]) throws {
        guard authorized, let auth = hello["auth"] as? [String: Any], auth["role"] as? String == "operator",
              let scopes = auth["scopes"] as? [String], scopes == OpenClawDeviceIdentity.scopes else {
            throw OpenClawRPCFailure(method: "connect", authoritative: true, code: "GRANTED_SCOPE_MISMATCH")
        }
        if personalSignIn {
            guard auth["method"] as? String == "tailscale" else {
                throw OpenClawRPCFailure(method: "connect", authoritative: true, code: "PERSONAL_AUTH_REQUIRED")
            }
            guard let features = hello["features"] as? [String: Any],
                  (features["capabilities"] as? [String])?.contains("profile-binding-v1") == true else {
                throw OpenClawRPCFailure(method: "connect", authoritative: true, code: "PROFILE_BINDING_UNAVAILABLE")
            }
            // This path never persists or sends bearer tokens, even if the
            // Gateway returns one. Verified Tailscale auth is required each time.
            grantedScopes = scopes; gatewayToken = nil
            return
        }
        guard let issued = auth["deviceToken"] as? String, !issued.isEmpty, issued.utf8.count <= 16384, var saved = credentials else {
            throw OpenClawRPCFailure(method: "connect", authoritative: true, code: "DEVICE_TOKEN_MISSING")
        }
        if saved.deviceToken != issued {
            saved.deviceToken = issued; saved.scopes = scopes
            try store.save(saved); credentials = saved
        }
        savedSignIn = .saved
        grantedScopes = scopes
        // Only the issued device token survives a successful sign-in.
        gatewayToken = nil
    }
    func confirmPersonalProfile(_ response: [String: Any]) throws {
        guard authorized, personalSignIn, grantedScopes == OpenClawDeviceIdentity.scopes,
              var saved = credentials, let endpoint = connection.personalEndpoint,
              let profile = response["profile"] as? [String: Any], let id = profile["id"] as? String,
              !id.isEmpty, id.count <= 128, id != "gateway-owner",
              !id.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) else {
            throw OpenClawRPCFailure(method: "users.self", authoritative: true, code: "VERIFIED_PROFILE_REQUIRED")
        }
        guard saved.personalProfileID == nil || saved.personalProfileID == id else {
            throw OpenClawRPCFailure(method: "users.self", authoritative: true, code: "PROFILE_CHANGED")
        }
        if saved.personalProfileID == nil {
            saved.personalEndpoint = endpoint; saved.personalProfileID = id
            saved.deviceToken = nil; saved.scopes = OpenClawDeviceIdentity.scopes
            try store.save(saved); credentials = saved
        }
        savedSignIn = .saved
        let name = profile["displayName"] as? String ?? "Verified user"
        verifiedProfileName = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(80).map(String.init).joined())
    }
    func release(owner: UUID) {
        leases.remove(owner)
        if leases.isEmpty { tunnel.stop() }
    }
}

@MainActor enum RemoteOpenClawRuntimes {
    private static var values: [String: RemoteOpenClawRuntime] = [:]
    static func savedSignIn(_ id: UUID, privateTest: Bool) -> RemoteSavedSignIn? {
        values[OpenClawKeychainStore.service(privateTest: privateTest) + id.uuidString]?.savedSignIn
    }
    static func runtime(_ connection: RemoteOpenClawConnection, privateTest: Bool = WorkspaceEnvironment.current.remoteTest) throws -> RemoteOpenClawRuntime {
        let key = OpenClawKeychainStore.service(privateTest: privateTest) + connection.id.uuidString
        if let value = values[key] {
            guard value.connection == connection else { throw nativeFailure("Connection settings changed. Close the old private connection before reconnecting.") }
            return value
        }
        let value = try RemoteOpenClawRuntime(connection: connection, privateTest: privateTest); values[key] = value; return value
    }
    static func forgetRuntime(_ id: UUID, privateTest: Bool = WorkspaceEnvironment.current.remoteTest) { values.removeValue(forKey: OpenClawKeychainStore.service(privateTest: privateTest) + id.uuidString)?.revoke() }
    static func closeAll() { values.values.forEach { $0.revoke() }; values.removeAll() }
}

/// Private build refuses unrelated live provider access, including automatic
/// account inspection. This transport never reads an account/configuration file.
@MainActor final class UnavailableRemoteTestTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity? { nil }
    let agent: String
    init(agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { throw nativeFailure("This private build connects only configured remote OpenClaw teammates.") }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Remote connection is unavailable.") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {
        ConnectionDetail(agent: agent, installed: false, signedIn: false, account: "Disabled in private remote test", model: "Not checked", effort: "Not checked", speed: "Not checked", permissions: "No access", usage: [], models: [], note: nil)
    }
}
