import Foundation
import CryptoKit
import Security

/// Only these typed fields can leave a failed RPC. Gateway prose and arbitrary
/// details are never logged or shown, even when they resemble an error code.
struct OpenClawRPCFailure: LocalizedError {
    let method: String
    let authoritative: Bool
    let code: String
    var pairingRequestID: String?
    var preserveRun = false
    var errorDescription: String? {
        if let pairingRequestID { return "connect: PAIRING_REQUIRED. Approve request \(pairingRequestID) on the remote Mac, then reconnect." }
        if preserveRun { return "\(method): \(code). Connection stopped. Reconnect as the original person to check any pending reply; nothing was resent." }
        return "\(method): \(code)." + (authoritative ? " Request refused; no broader permission was requested." : " Connection interrupted; reconnect to check the original reply. Nothing was resent.")
    }
    static func sanitized(method: String, error: [String: Any]?) -> Self {
        let allowed: Set<String> = ["INVALID_REQUEST", "NOT_PAIRED", "PAIRING_REQUIRED", "FORBIDDEN", "UNAUTHORIZED", "UNAVAILABLE", "NOT_FOUND", "CONFLICT", "RATE_LIMITED", "AUTH_TOKEN_MISMATCH", "AUTH_TOKEN_MISSING", "AUTH_SCOPE_MISMATCH", "AUTH_DEVICE_TOKEN_MISMATCH", "OPERATOR_ACCESS_DENIED", "DEVICE_AUTH_NONCE_REQUIRED", "DEVICE_AUTH_NONCE_MISMATCH", "DEVICE_AUTH_SIGNATURE_INVALID", "DEVICE_AUTH_SIGNATURE_EXPIRED", "DEVICE_AUTH_DEVICE_ID_MISMATCH", "DEVICE_AUTH_PUBLIC_KEY_INVALID"]
        let details = error?["details"] as? [String: Any]
        // OpenClaw's own word that this key now holds a different session, or none.
        if details?["reason"] as? String == "session-changed" { return Self(method: method, authoritative: true, code: "SESSION_CHANGED") }
        let code = [details?["code"] as? String, error?["code"] as? String].compactMap { $0 }.first(where: allowed.contains) ?? "REJECTED"
        var request: String?
        if method == "connect", code == "PAIRING_REQUIRED", let value = details?["requestId"] as? String,
           value.count == 36, UUID(uuidString: value) != nil { request = value }
        return Self(method: method, authoritative: true, code: code, pairingRequestID: request)
    }
}

/// Wire contract taken from OpenClaw 2026.11.1's device-auth.ts (v3) and
/// device-identity.ts. No OpenClaw configuration or credential store is read.
struct OpenClawDeviceIdentity {
    let key: Curve25519.Signing.PrivateKey
    init(raw: Data? = nil) throws { key = try raw.map { try Curve25519.Signing.PrivateKey(rawRepresentation: $0) } ?? Curve25519.Signing.PrivateKey() }
    var id: String { SHA256.hash(data: key.publicKey.rawRepresentation).map { String(format: "%02x", $0) }.joined() }
    static func base64URL(_ data: Data) -> String { data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    static let scopes = ["operator.sessions.write"]
    static let clientID = "gateway-client", clientMode = "ui", platform = "darwin", deviceFamily = "Mac"
    func payload(nonce: String, signedAt: Int64, token: String) -> String {
        ["v3", id, Self.clientID, Self.clientMode, "operator", Self.scopes.joined(separator: ","), String(signedAt), token, nonce, Self.platform, Self.deviceFamily.lowercased()].joined(separator: "|")
    }
    func device(nonce: String, signedAt: Int64, token: String) throws -> [String: Any] {
        guard !nonce.isEmpty, nonce.utf8.count <= 4096, signedAt >= 0 else { throw nativeFailure("connect: INVALID_CHALLENGE.") }
        return ["id": id, "publicKey": Self.base64URL(key.publicKey.rawRepresentation),
                "signature": Self.base64URL(try key.signature(for: Data(payload(nonce: nonce, signedAt: signedAt, token: token).utf8))),
                "signedAt": signedAt, "nonce": nonce]
    }
}

struct OpenClawCredentials: Codable {
    let binding: String
    let privateKey: Data
    var deviceToken: String?
    var scopes: [String] = []
    var personalEndpoint: String?
    var personalProfileID: String?
}
enum OpenClawCredentialReadError: LocalizedError {
    case approvalRequired

    var errorDescription: String? { "Saved sign-in needs macOS approval. Allow Keychain access when you connect in Teammates." }

    static func requiresApproval(_ status: OSStatus) -> Bool {
        [errSecInteractionNotAllowed, errSecUserCanceled, errSecAuthFailed].contains(status)
    }
}
@MainActor protocol OpenClawCredentialStore {
    func load() throws -> OpenClawCredentials?
    func save(_ value: OpenClawCredentials) throws
}
/// Constructing this object does not touch Keychain. Every actual operation checks
/// the current, explicit in-app authorization (not a saved preference).
@MainActor final class OpenClawKeychainStore: OpenClawCredentialStore {
    let connectionID: UUID
    let service: String
    var authorized: () -> Bool
    static func service(privateTest: Bool) -> String { privateTest ? "app.silkwire.remote-openclaw.private-test.v1" : (AppEdition.current ?? .staging).openClawService }
    init(connectionID: UUID, privateTest: Bool = WorkspaceEnvironment.current.remoteTest, authorized: @escaping () -> Bool) {
        self.connectionID = connectionID; self.authorized = authorized; service = Self.service(privateTest: privateTest)
    }
    init(connectionID: UUID, service: String, authorized: @escaping () -> Bool) {
        self.connectionID = connectionID
        self.service = service
        self.authorized = authorized
    }
    private var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: connectionID.uuidString.lowercased(), kSecAttrSynchronizable as String: false] }
    func load() throws -> OpenClawCredentials? {
        guard let data = try loadData() else { return nil }
        guard let value = try? JSONDecoder().decode(OpenClawCredentials.self, from: data) else { throw nativeFailure("Keychain: credential read failed.") }
        return value
    }
    func loadData() throws -> Data? {
        guard authorized(), RehearsalKeychain.available else { throw nativeFailure("Keychain access needs your approval in Connections.") }
        var request = RehearsalKeychain.scoped(query); request[kSecReturnData as String] = true; request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        if OpenClawCredentialReadError.requiresApproval(status) { throw OpenClawCredentialReadError.approvalRequired }
        guard status == errSecSuccess, let data = item as? Data else {
            throw nativeFailure("Keychain: credential read failed (\(status)).")
        }
        return data
    }
    func save(_ value: OpenClawCredentials) throws {
        try saveData(JSONEncoder().encode(value))
    }
    func saveData(_ data: Data) throws {
        guard authorized(), RehearsalKeychain.available else { throw nativeFailure("Keychain access needs your approval in Connections.") }
        let status = SecItemUpdate(RehearsalKeychain.scoped(query) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query; item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(RehearsalKeychain.scoped(item, adding: true) as CFDictionary, nil) == errSecSuccess else { throw nativeFailure("Keychain: credential save failed.") }
        } else if status != errSecSuccess { throw nativeFailure("Keychain: credential save failed (\(status)).") }
    }
}
