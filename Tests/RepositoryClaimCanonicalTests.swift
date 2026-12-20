import Foundation
import Darwin

@main struct RepositoryClaimCanonicalTests {
    static var count = 0
    static func check(_ ok: @autoclosure () throws -> Bool,_ label:String) throws {guard try ok() else {throw nativeFailure("FAIL " + label)};count += 1;print("PASS " + label)}
    static func refuses(_ label:String,_ body:() throws -> Void) throws {do {try body()} catch {count += 1;print("PASS " + label);return};throw nativeFailure("FAIL accepted " + label)}
    @MainActor static func main() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Silkwire-CanonicalClaims-" + UUID().uuidString)
        let repo = root.appendingPathComponent("source"), registry = root.appendingPathComponent("claims")
        for dir in ["src","other"] {try fm.createDirectory(at:repo.appendingPathComponent(dir),withIntermediateDirectories:true);try Data("synthetic\n".utf8).write(to:repo.appendingPathComponent(dir + "/Shared.swift"))}
        let env = ["PATH":"/usr/bin:/bin","GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1","GIT_TERMINAL_PROMPT":"0"]
        func git(_ args:[String]) async throws {let value = try await NativeProcess.run(executable:"/usr/bin/git",arguments:args,directory:repo,environment:env);guard value.exitCode == 0 else {throw nativeFailure(value.stderr)}}
        try await git(["init","-q"]);try await git(["add","."]);try await git(["-c","user.name=Synthetic","-c","user.email=fixture@example.com","-c","commit.gpgsign=false","commit","-qm","Synthetic"])
        let claims = RepositoryClaims(root:registry), whole = try await claims.source(repo), nested = try await claims.source(repo.appendingPathComponent("src"))
        try check(whole.root == nested.root && nested.prefix == "src","root and subfolder use one canonical root and repository-relative prefix")
        let clone = root.appendingPathComponent("clone");try await git(["clone","-q",repo.path,clone.path]);try claims.alias(clone,source:whole)
        // Encounter the descendant FIRST, before source(clone) has cached anything.
        let cloneChild = try await RepositoryClaims(root:registry).source(clone.appendingPathComponent("src"))
        try check(cloneChild.repository == whole.repository && cloneChild.prefix == "src","clone descendant retains provenance before a root lookup and after restart")
        let nestedOriginClone = root.appendingPathComponent("clone-from-nested-grant")
        try await git(["clone","-q",repo.path,nestedOriginClone.path]);try claims.alias(nestedOriginClone,source:nested)
        let nestedOrigin = try await claims.source(nestedOriginClone.appendingPathComponent("src"))
        try check(nestedOrigin.repository == whole.repository && nestedOrigin.prefix == "src","a clone registered through a subfolder grant does not apply that grant prefix twice")
        let worktree = root.appendingPathComponent("worktree");try await git(["worktree","add","-qb","fixture",worktree.path])
        let privateChild = try await claims.source(worktree.appendingPathComponent("src"))
        func claim(_ source:RepositoryClaimSource,_ path:String,_ owner:String = "codex",_ project:String = "Project A") throws -> WorkspaceTask {try claims.begin(owner:owner,folder:UUID().uuidString,title:"Canonical probe",paths:[path],source:source,project:project,room:owner+project,roomName:owner+project,worker:"fg",taskID:nil)}
        let first = try claim(nested,"./temporary/../SHARED.swift/")
        try check(first.paths == ["src/shared.swift"],"case, dot-dot and trailing slash normalize after the grant prefix")
        for source in [whole,cloneChild,privateChild] {try refuses("repo, clone and private worktree cannot bypass nested claim") {_ = try claim(source,source.prefix == "src" ? "Shared.swift" : "src/Shared.swift","claude","Project B")}}
        let sibling = try await claims.source(repo.appendingPathComponent("other"));let second = try claim(sibling,"Shared.swift","claude","Project B")
        try check(second.paths == ["other/shared.swift"] && second.reservesPaths,"same filenames in different directories and Projects remain independent")
        try refuses("whole folder conflicts with descendant claim") {_ = try claim(whole,"src","eve")}
        try claims.complete(.init(task:first.id,generation:first.generation!,worker:"fg"),status:"review",confirmed:true)
        let folder = try claim(nested,"")
        try refuses("empty subfolder scope holds that folder across clone provenance") {_ = try claim(cloneChild,"new.swift","eve")}
        try check(folder.paths == ["src"],"empty subfolder scope does not claim unrelated sibling folders")
        // Old boards accessed through root, nested grant and private clone all
        // migrate into the SAME exclusion domain; both conflicting rows survive.
        let storage = root.appendingPathComponent("old"), jobs = root.appendingPathComponent("jobs"), migrationClaims = RepositoryClaims(root:root.appendingPathComponent("migration-claims"))
        try migrationClaims.alias(clone,source:whole)
        var rooms: [LegacyClaimMigration.Room] = []
        for (index,url) in [repo,repo.appendingPathComponent("src"),clone.appendingPathComponent("src")].enumerated() {
            let room = UUID(), project = UUID(), id = UUID().uuidString.lowercased(), owner = index == 1 ? "claude" : "codex"
            let directory = storage.appendingPathComponent(room.uuidString.lowercased());try fm.createDirectory(at:directory,withIntermediateDirectories:true)
            var old = WorkspaceTask(title:"Finished without proof",folderID:id,paths:[index == 0 ? "src/Shared.swift" : "Shared.swift"],owner:owner);old.status = "review"
            try JSONEncoder().encode([old]).write(to:directory.appendingPathComponent("task-board.json"))
            rooms.append(.init(id:room,projectID:project,name:"Migration room \(index)",grants:[.init(id:id,name:"Synthetic",root:url)],cards:[]))
        }
        let migration = LegacyClaimMigration(claims:migrationClaims,storage:storage,jobs:jobs,rooms:rooms)
        try await migration.run();let imported = try migrationClaims.tasks()
        try check(imported.count == 3 && imported.allSatisfy {$0.reservesPaths && $0.repositoryID == whole.repository && $0.paths == ["src/shared.swift"]},"root, subfolder and clone old boards preserve all three unproved-finished holds in canonical scope")
        try check(imported.allSatisfy {LegacyClaimMigration.conflictMessage(for:$0,in:imported)?.contains("No owner was selected") == true},"every conflicting migrated row shows reconciliation is required")
        try refuses("migration holds refuse overlapping source work") {_ = try migrationClaims.begin(owner:"eve",folder:"new",title:"Blocked",paths:["src/Shared.swift"],source:whole,project:"Other",room:"new",roomName:"New",worker:"fg",taskID:nil)}
        _ = try migrationClaims.begin(owner:"eve",folder:"new",title:"Allowed",paths:["other/Shared.swift"],source:whole,project:"Other",room:"new",roomName:"New",worker:"fg",taskID:nil)
        try check(true,"same basename outside the migrated conflict remains available")
        let ids = Set(imported.map(\.id));try await migration.run()
        try check(try Set(migrationClaims.tasks().filter {$0.legacyOrigin != nil}.map(\.id)) == ids,"canonicalized migration retry does not duplicate or resurrect holds")
        let older = RepositoryClaims(root:root.appendingPathComponent("pre-fix-shared"))
        var ambiguous = WorkspaceTask(title:"Old shared claim",folderID:"old",paths:["Shared.swift"],owner:"codex")
        ambiguous.repositoryID = whole.repository;ambiguous.roomID = "old";ambiguous.roomName = "Old shared room"
        try older.transaction {$0.tasks.append(ambiguous)}
        let protected = try older.tasks()[0]
        try check(protected.reservesPaths && protected.paths == [""] && protected.originalClaimPaths == ["Shared.swift"] && protected.scopeRecovery != nil,"pre-fix shared claims with unknown root retain their record and conservatively hold the repository")
        try refuses("new nested claims cannot bypass a pre-fix shared hold") {_ = try older.begin(owner:"claude",folder:"new",title:"Blocked",paths:["Shared.swift"],source:nested,project:"P",room:"new",roomName:"New",worker:"fg",taskID:nil)}
        print("PASS: \(count) canonical claim and migration checks; no providers")
    }
}
