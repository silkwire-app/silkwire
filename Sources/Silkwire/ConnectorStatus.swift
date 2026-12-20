import Foundation
import CoreFoundation

/// Discovery, account confirmation and room connectivity are separate facts.
/// Confirmed means only that the official connector reported the expected account
/// kind. It does not establish subscription entitlement or a working conversation.
enum ConnectorStatus: String, Codable, CaseIterable {
    case missing, notChecked, signedOut, confirmed, unavailable, unsupportedAccount

    var label: String {
        switch self {
        case .missing: return "Connector not installed"
        case .notChecked: return "Connector found · account not checked"
        case .signedOut: return "Signed out"
        case .confirmed: return "Account confirmed by connector"
        case .unavailable: return "Account check unavailable"
        case .unsupportedAccount: return "Different account type · no API fallback"
        }
    }
}

/// Parse only official status responses, never credential storage or diagnostics.
/// Missing fields, unknown schemas, failed commands and API accounts are NOT a
/// signed-out result. Claude documents exit 1 when not authenticated.
enum ConnectorAccountStatus {
    static func claude(stdout: String, exitCode: Int32, truncated: Bool) -> ConnectorStatus {
        guard !truncated, [0, 1].contains(exitCode),
              let value = (try? JSONSerialization.jsonObject(with: Data(stdout.utf8))) as? [String: Any],
              let number = value["loggedIn"] as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return .unavailable }
        if !number.boolValue { return .signedOut }
        guard exitCode == 0 else { return .unavailable }
        switch value["authMethod"] as? String {
        case "claude.ai": return .confirmed
        case "api-key": return .unsupportedAccount
        default: return .unavailable
        }
    }

    static func codex(_ response: [String: Any]) -> ConnectorStatus {
        guard let account = response["account"] else { return .unavailable }
        if account is NSNull { return .signedOut }
        guard let value = account as? [String: Any] else { return .unavailable }
        switch value["type"] as? String {
        case "chatgpt": return .confirmed
        case "apiKey": return .unsupportedAccount
        default: return .unavailable
        }
    }
}
