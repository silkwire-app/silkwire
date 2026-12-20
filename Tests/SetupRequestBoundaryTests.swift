import Foundation
import Darwin

/// Real transports and child processes. These executables know only the synthetic account
/// responses below. Record method names, never the request bodies or environment.
@main struct SetupRequestBoundaryTests {
    @MainActor static func main() async throws {
        let root = SilkwireTemporary.directory.appendingPathComponent("setup-boundary")
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let record = root.appendingPathComponent("calls")
        func launcher(_ name: String, _ script: String) throws -> String {
            let file = root.appendingPathComponent(name)
            try ("#!/bin/bash\nrecord='" + record.path + "'\necho " + name + " >> \"$record\"\n" + script)
                .write(to: file, atomically: true, encoding: .utf8)
            guard chmod(file.path, 0o700) == 0 else { throw nativeFailure("fixture chmod") }
            return file.path
        }
        let claude = try launcher("claude", #"""
        if [[ "$*" == 'auth status' ]]; then
            echo auth-status >> "$record"
            echo '{"loggedIn":true,"authMethod":"claude.ai"}'
            exit 0
        fi
        while IFS= read -r request; do
          case "$request" in
            *get_usage*) echo get_usage >> "$record"; echo '{"rate_limits":{"five_hour":{"utilization":23}}}' ;;
            *list_models*) echo list_models >> "$record"; echo '{"models":[]}' ;;
            *) echo unexpected >> "$record"; exit 1 ;;
          esac
        done
        """#)
        let codex = try launcher("codex", #"""
        [[ "$1" == app-server ]] || { echo unexpected >> "$record"; exit 1; }
        while IFS= read -r request; do
          method=$(echo "$request" | /usr/bin/sed -E 's/.*"method":"([^"]*)".*/\1/' | /usr/bin/tr -d '\\')
          echo "$method" >> "$record"
          case "$method" in
            initialized) continue ;;
            initialize|config/read) answer='{}' ;;
            account/read) answer='{"account":{"type":"chatgpt"}}' ;;
            model/list) answer='{"data":[]}' ;;
            account/rateLimits/read) answer='{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300}}}' ;;
            *) echo unexpected >> "$record"; exit 1 ;;
          esac
          id=$(echo "$request" | /usr/bin/sed -E 's/.*"id":([0-9]+).*/\1/')
          printf '{"id":%s,"result":%s}\n' "$id" "$answer"
        done
        """#)
        func calls() -> [String] {
            ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        let library = root.appendingPathComponent("Library")
        let env = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            if agent == "claude" { return NativeClaudeTransport(directory: root, executable: claude) }
            precondition(agent == "codex")
            return NativeCodexTransport(directory: root, executable: codex)
        }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        func require(_ condition: Bool, _ reason: String) throws {
            guard condition else { throw nativeFailure("FAIL " + reason + " calls " + calls().description) }
            print("PASS " + reason)
        }
        func settle() async throws {
            for _ in 0..<1000 {
                try await Task.sleep(for: .milliseconds(20))
                if !store.connectionsLoading && !store.usageLoading { return }
            }
            throw nativeFailure("Reading did not settle")
        }
        let source = StoreProviderSetupSource(store: store, scanner: { ProviderScan(claudeCode: claude, codexCLI: codex) })
        source.detect()
        let states = Dictionary(uniqueKeysWithValues: SetupProvider.allCases.map { ($0, source.state($0)) })
        let picked = TeammatePickerRules.preselected(states, context: .setup)
        _ = SetupFlow.connectPlan(selected: Array(picked), states: states)
        store.refreshConnections()
        store.refreshUsage()
        try await settle()
        try require(picked == [.claude, .chatGPT] && calls().isEmpty && source.installConsent == nil && source.accounts.running == nil,
                    "finding and picking both providers runs neither tool")
        store.refreshConnections(including: ["claude", "codex"])
        try await settle()
        let before = calls()
        try require(store.connectionDetails.count == 2 && store.connectionDetails.allSatisfy(\.signedIn) && store.addedTeammates.isEmpty,
                    "real transports confirm both synthetic accounts while unadded")
        try require(before.sorted() == ["claude", "auth-status", "codex", "initialize", "initialized", "account/read"].sorted(),
                    "only sign-in status crossed the request boundary")
        try require(store.addTeammates(["claude", "codex"]), "add both for the positive control")
        store.refreshUsage()
        try await settle()
        try require(calls().filter { $0 == "get_usage" }.count == 1 && calls().filter { $0 == "account/rateLimits/read" }.count == 1 && !calls().contains("unexpected"),
                    "positive control reached both native usage requests exactly once")
        print("Recorded methods", calls())
    }
}
