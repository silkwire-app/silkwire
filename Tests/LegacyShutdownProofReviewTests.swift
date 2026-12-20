import Foundation
import Darwin

@main struct LegacyShutdownProofReviewTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Silkwire-LegacyExitProof-" + UUID().uuidString)
        let room = UUID(), workspace = UUID(), project = UUID(), folder = UUID().uuidString.lowercased()
        let storage = root.appendingPathComponent("old"), directory = storage.appendingPathComponent(room.uuidString.lowercased())
        let run = directory.appendingPathComponent("codex/" + workspace.uuidString)
        try FileManager.default.createDirectory(at:run,withIntermediateDirectories:true)
        var task = WorkspaceTask(title:"Finished foreground with an unproved background worker",folderID:folder,paths:["held.txt"],owner:"codex")
        task.status = "review";task.workspaceID = workspace.uuidString
        try JSONEncoder().encode([task]).write(to:directory.appendingPathComponent("task-board.json"))
        try JSONSerialization.data(withJSONObject:["id":workspace.uuidString,"owner":"codex","finishedAt":"synthetic","physicalExitConfirmed":true]).write(to:run.appendingPathComponent("receipt.json"))
        var card = BackgroundJobCard(id:UUID(),agent:"codex",title:"Finished label alone",originRequestID:"synthetic",work:"{}",workspaceID:workspace)
        card.phase = .completed // no persisted verification of THIS worker's exit
        let claims = RepositoryClaims(root:root.appendingPathComponent("claims"))
        try await LegacyClaimMigration(claims:claims,storage:storage,jobs:root.appendingPathComponent("jobs"),rooms:[.init(id:room,projectID:project,name:"Proof review",grants:[],cards:[card])]).run()
        let tasks = try claims.tasks(), passed = tasks.count == 1 && tasks[0].reservesPaths && tasks[0].legacyHistory != true
        print("\(passed ? "PASS" : "FAIL") foreground exit proof never substitutes for a different background worker's shutdown proof")
        exit(passed ? 0 : 1)
    }
}
