import Foundation
import Darwin

@main struct ConnectorStatusTests {
    static func emit(_ value: [String: Any]) { print(String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)); fflush(stdout) }
    static func fixture() -> Never {
        let mode = (try? String(contentsOfFile: "mode", encoding: .utf8)) ?? "unknown"
        func record(_ method: String) {
            let file = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("methods")
            var data = (try? Data(contentsOf: file)) ?? Data(); data.append(Data((method + "\n").utf8)); try! data.write(to: file)
        }
        if CommandLine.arguments.dropFirst().first == "auth" {
            guard Array(CommandLine.arguments.dropFirst()) == ["auth", "status"] else { exit(86) }
            record("auth status")
            switch mode {
            case "confirmed": emit(["loggedIn": true, "authMethod": "claude.ai", "email": "fixture@example.invalid"]); exit(0)
            case "signedOut": emit(["loggedIn": false]); exit(1)
            case "unsupported": emit(["loggedIn": true, "authMethod": "api-key"]); exit(0)
            case "failed": print("private-diagnostic"); exit(2)
            case "badExit": emit(["loggedIn": false]); exit(2)
            case "truncated": print(String(repeating: "x", count: 70_000)); exit(0)
            default: emit(["futureSchema": true]); exit(0)
            }
        }
        guard CommandLine.arguments.contains("app-server") else { exit(87) }
        while let line = readLine() {
            guard let request = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], let method = request["method"] as? String else { exit(88) }
            record(method)
            guard ["initialize", "initialized", "account/read", "model/list", "config/read", "account/rateLimits/read"].contains(method) else { exit(89) }
            guard let id = request["id"] else { continue }
            if mode == "initFailed" && method == "initialize" || mode == "failed" && method == "account/read" || mode == "ancillaryFailed" && method == "model/list" {
                emit(["id": id, "error": ["code": -1, "message": "private-diagnostic"]]); continue
            }
            if mode == "closed" && method == "account/read" { exit(2) }
            var result: [String: Any] = [:]
            if method == "account/read" {
                guard (request["params"] as? [String: Any])?["refreshToken"] as? Bool == false else { exit(90) }
                switch mode {
                case "confirmed", "ancillaryFailed": result = ["account": ["type": "chatgpt", "email": "fixture@example.invalid"]]
                case "signedOut": result = ["account": NSNull()]
                case "unsupported": result = ["account": ["type": "apiKey"]]
                case "futureType": result = ["account": ["type": "future"]]
                default: result = [:]
                }
            }
            if method == "model/list" { result = ["data": []] }
            emit(["id": id, "result": result])
        }
        exit(0)
    }
    @MainActor static func main() async throws {
        if CommandLine.arguments.count > 1 { fixture() }
        var checks = 0
        func check(_ value: Bool, _ label: String) { precondition(value, label); checks += 1 }
        func claude(_ json: String, _ exit: Int32 = 0, _ truncated: Bool = false) -> ConnectorStatus {
            ConnectorAccountStatus.claude(stdout: json, exitCode: exit, truncated: truncated)
        }
        check(claude(#"{"loggedIn":true,"authMethod":"claude.ai"}"#) == .confirmed, "official Claude account")
        check(claude(#"{"loggedIn":false}"#, 1) == .signedOut, "explicit official signed-out status accepts documented exit 1")
        for json in ["", "not json", "{}", #"{"loggedIn":"false"}"#, #"{"loggedIn":0}"#, #"{"loggedIn":1,"authMethod":"claude.ai"}"#, #"{"loggedIn":true,"authMethod":"future"}"#] {
            check(claude(json) == .unavailable, "unknown/malformed status is unavailable")
        }
        check(claude(#"{"loggedIn":false}"#, 2) == .unavailable, "failed command is not signed out")
        check(claude(#"{"loggedIn":true,"authMethod":"claude.ai"}"#, 1) == .unavailable, "failed confirmation not trusted")
        check(claude(#"{"loggedIn":false}"#, 0, true) == .unavailable, "truncated status is unavailable")
        check(claude(#"{"loggedIn":true,"authMethod":"api-key"}"#) == .unsupportedAccount, "API auth not mislabeled as signed out or subscription")
        for response in [[:], ["account": [:]], ["account": false], ["account": ["type": "future"]]] as [[String: Any]] {
            check(ConnectorAccountStatus.codex(response) == .unavailable, "unknown Codex response not signed out")
        }
        check(ConnectorAccountStatus.codex(["account": NSNull()]) == .signedOut, "explicit null account is signed out")
        check(ConnectorAccountStatus.codex(["account": ["type": "apiKey"]]) == .unsupportedAccount, "Codex API auth separate")

        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("Synthetic connector status " + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { NativeProcess.shutdownOwnedGroups(); try? files.removeItem(at: root) }
        // Copy THIS test executable, never launch the owner's installed connectors.
        let executable = root.appendingPathComponent("fake official connector")
        try files.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: executable)
        chmod(executable.path, 0o700)
        for provider in ["claude", "codex"] {
            let modes: [(String, ConnectorStatus)] = [("confirmed", .confirmed), ("signedOut", .signedOut), ("unsupported", .unsupportedAccount), ("failed", .unavailable), ("unknown", .unavailable)]
                + (provider == "claude" ? [("badExit", .unavailable), ("truncated", .unavailable)] : [("futureType", .unavailable), ("initFailed", .unavailable), ("closed", .unavailable), ("ancillaryFailed", .confirmed)])
            for (mode, expected) in modes {
                let folder = root.appendingPathComponent(provider + "-" + mode)
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                try mode.write(to: folder.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
                let transport: NativeAgentTransport = provider == "claude" ? NativeClaudeTransport(directory: folder, executable: executable.path) : NativeCodexTransport(directory: folder, executable: executable.path)
                let result = try await transport.connectionDetail(); transport.close()
                check(result.installed && result.connectorStatus == expected && result.signedIn == (expected == .confirmed), "fake connector status: " + provider + "/" + mode)
                check(!(result.note ?? "").contains("private-diagnostic") && !result.account.contains("private-diagnostic"), "private diagnostic suppressed")
                let methods = try String(contentsOf: folder.appendingPathComponent("methods"), encoding: .utf8)
                check(!methods.contains("login") && !methods.contains("turn/") && !methods.contains("thread/"), "account inspection never signs in or sends")
                if provider == "claude" { check(methods == "auth status\n", "official Claude status only") }
                else { check(methods.contains("account/read" ) || mode == "initFailed", "official account/read") }
            }
            let absent: NativeAgentTransport = provider == "claude" ? NativeClaudeTransport(directory: root, executable: root.appendingPathComponent("missing").path) : NativeCodexTransport(directory: root, executable: root.appendingPathComponent("missing").path)
            let missing = try await absent.connectionDetail(); absent.close()
            check(!missing.installed && missing.connectorStatus == .missing, "missing launcher not checked")
        }
        var detail = ConnectionDetail(agent: "claude", installed: true, signedIn: false, account: "Fixture", model: "Default", effort: "Default", speed: "Default", permissions: "None", usage: [], models: [])
        check(detail.connectorStatus == .unavailable, "legacy false does not prove signed out")
        for status in ConnectorStatus.allCases {
            detail.recordAccountStatus(status)
            let decoded = try JSONDecoder().decode(ConnectionDetail.self, from: JSONEncoder().encode(detail))
            check(decoded.accountStatus == status && decoded.signedIn == (status == .confirmed), "status round-trip")
        }
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(detail)) as! [String: Any]
        old.removeValue(forKey: "accountStatus"); old["signedIn"] = false
        let legacy = try JSONDecoder().decode(ConnectionDetail.self, from: JSONSerialization.data(withJSONObject: old))
        check(legacy.accountStatus == nil && legacy.connectorStatus == .unavailable, "old wire payload still decodes conservatively")
        print("PASS: \(checks) fake official connector account-state checks; no real providers or accounts")
    }
}
