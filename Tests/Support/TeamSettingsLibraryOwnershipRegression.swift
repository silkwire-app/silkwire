@testable import SilkwireCore
import Foundation

/// The offscreen harness calls this around the complete suite, so the assertions
/// run after the suite's deferred cleanup. This helper never removes the library.
@MainActor enum TeamSettingsLibraryOwnershipRegression {
    static func run(_ suite: () async throws -> Void) async throws {
        let environment = WorkspaceEnvironment.current
        guard environment.agentTest else { throw nativeFailure("Ownership regression requires the private agent-test harness") }
        try AgentTestSession.validate(library: environment.library)
        let library = environment.library
        let root = library.deletingLastPathComponent()
        let sentinel = library.appendingPathComponent("team-settings-library-sentinel.txt")
        let expected = Data(("Harness-owned sentinel " + UUID().uuidString + "\n").utf8)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try expected.write(to: sentinel, options: .withoutOverwriting)
        let before: [String: Any] = ["library": library.path, "sentinel": sentinel.path,
                                     "expectedBase64": expected.base64EncodedString()]
        try JSONSerialization.data(withJSONObject: before, options: [.prettyPrinted, .sortedKeys])
            .write(to: root.appendingPathComponent("library-ownership-before.json"))
        print("REGRESSION PASS harness supplied its library and sentinel before the suite")

        try await suite()

        var isDirectory: ObjCBool = false
        let libraryRemains = FileManager.default.fileExists(atPath: library.path, isDirectory: &isDirectory) && isDirectory.boolValue
        let sentinelUnchanged = (try? Data(contentsOf: sentinel)) == expected
        let after: [String: Any] = ["libraryRemains": libraryRemains, "sentinelUnchanged": sentinelUnchanged]
        try JSONSerialization.data(withJSONObject: after, options: [.prettyPrinted, .sortedKeys])
            .write(to: root.appendingPathComponent("library-ownership-after.json"))
        guard libraryRemains else { throw nativeFailure("REGRESSION FAIL suite deleted the harness-owned library") }
        print("REGRESSION PASS harness-owned library remains after the suite's deferred cleanup")
        guard sentinelUnchanged else { throw nativeFailure("REGRESSION FAIL suite removed or changed the harness sentinel") }
        print("REGRESSION PASS harness sentinel remains byte-identical after the suite's deferred cleanup")
    }
}
