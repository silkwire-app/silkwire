import Foundation
import AppKit
@main struct SameProjectRoomsTests {
    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        guard AgentTestOffscreen.install() else { fatalError("Offscreen rules required") }
        for label in ["C", "CLAIM-D", "CLAIM-E"] {
            let prompt = "Quoted history SPV:C\n" + NativeRoom.currentRequestHeader + "\nSPV:" + label + "\n\nReply as teammate."
            precondition(SameProjectTransport.requestLabel(in: prompt) == label, "Fixture must match the entire current request label")
        }
        print("PASS fixture exact current-request labels: C, CLAIM-D, CLAIM-E")
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Silkwire-SameProject-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Library"), withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
        let fixture = SameProjectVerification(environment: WorkspaceEnvironment(staging:true,library:root.appendingPathComponent("Library")))
        let store = fixture.makeStore()
        print("Synthetic evidence: " + fixture.evidence.path)
        let passed = await fixture.run(store)
        store.shutdown(); _ = await store.saveDurably()
        exit(passed ? 0 : 1)
    }
}
