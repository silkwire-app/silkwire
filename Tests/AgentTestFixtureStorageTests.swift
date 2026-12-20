import Foundation

// Regression for the private app fixture's reproduced missing-ledger refusal.
// The real storage API must reject an absent directory, then accept the fixture's
// existing private directory. No provider, command or application library is used.
@main struct AgentTestFixtureStorageTests {
    @MainActor static func main() async throws {
        let root = try NativeTemporaryDirectory.createWorkspace()
        let project = UUID(), room = UUID()
        do {
            _ = try await BackgroundWorkStorageSession.open(directory: root.appendingPathComponent("ledger"), projectID: project, conversationID: room)
            fatalError("Missing ledger must be refused")
        } catch BackgroundWorkStoreError.unsafePath {
            print("PASS: real storage reproduces the missing-ledger refusal")
        }
        let ledger = try AgentTestRoomDemo.prepareLedger(root)
        guard try AgentTestRoomDemo.prepareLedger(root).path == ledger.path else { fatalError("Reopen changed the ledger path") }
        print("PASS: preparing an existing fixture ledger is idempotent for reopen")
        _ = try await BackgroundWorkStorageSession.open(directory: ledger, projectID: project, conversationID: room)
        print("PASS: app fixture supplies an existing private ledger accepted by the real storage API")
        do {
            _ = try AgentTestRoomDemo.host(room, environment: WorkspaceEnvironment(staging: true, library: root))
            fatalError("Normal environment must not open demo hosts")
        } catch { print("PASS: ordinary environments cannot open demo hosts") }
        print("AgentTestFixtureStorageTests: 4 checks, 0 failures")
    }
}
