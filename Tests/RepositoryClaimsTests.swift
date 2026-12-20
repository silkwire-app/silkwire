import Foundation
import Darwin

@main struct RepositoryClaimsTests {
    static var count = 0
    static func check(_ condition: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try condition() else { throw nativeFailure("FAIL " + label) }; count += 1; print("PASS " + label)
    }
    static func refuses(_ label: String, _ body: () throws -> Void) throws {
        do { try body() } catch { count += 1;print("PASS " + label + ": " + error.localizedDescription);return };throw nativeFailure("FAIL accepted " + label)
    }
    static func fence(_ task: WorkspaceTask, _ worker: String = "fg") -> RepositoryClaimFence { .init(task:task.id,generation:task.generation!,worker:worker) }
    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        let arguments = CommandLine.arguments
        if arguments.count > 2, arguments[1] == "race" || arguments[1] == "abandon" {
            let claims = RepositoryClaims(root:URL(fileURLWithPath:arguments[2]));let source = RepositoryClaimSource(repository:arguments[3],root:arguments[4])
            if arguments[1] == "race" { while !FileManager.default.fileExists(atPath:arguments[5]) { usleep(1000) } }
            do {
                let value = try claims.begin(owner:arguments[6],folder:UUID().uuidString,title:"Concurrent claim",paths:[arguments[7]],source:source,project:arguments[8],room:arguments[9],roomName:arguments[9],worker:"fg",taskID:nil)
                if arguments[1] == "abandon" { try await abandon(claims:claims,task:value,source:source) }
                exit(0)
            } catch { print(error.localizedDescription);exit(3) }
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Silkwire-RepositoryClaims-"+UUID().uuidString)
        try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let repo = root.appendingPathComponent("source");try fm.createDirectory(at:repo.appendingPathComponent("src"),withIntermediateDirectories:true)
        try Data("baseline\n".utf8).write(to:repo.appendingPathComponent("src/File.swift"))
        let env = ["PATH":"/usr/bin:/bin","GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1","GIT_TERMINAL_PROMPT":"0"]
        func git(_ args:[String]) async throws { let result = try await NativeProcess.run(executable:"/usr/bin/git",arguments:args,directory:repo,environment:env);guard result.exitCode == 0 else { throw nativeFailure(result.stderr) } }
        try await git(["init","-q"]);try await git(["add","."]);try await git(["-c","user.name=Synthetic","-c","user.email=fixture@example.com","-c","commit.gpgsign=false","commit","-qm","Synthetic source"])
        let claims = RepositoryClaims(root:root.appendingPathComponent("claims"));let source = try await claims.source(repo)
        func claim(_ paths:[String],owner:String = "codex",room:String = "Room A",project:String = "Project A",source:RepositoryClaimSource? = nil) throws -> WorkspaceTask {
            try claims.begin(owner:owner,folder:UUID().uuidString,title:"Synthetic assignment",paths:paths,source:source ?? RepositoryClaimSource(repository:sourceID,root:repo.path),project:project,room:room,roomName:room,worker:"fg",taskID:nil)
        }
        let sourceID = source.repository
        let first = try claim(["src/File.swift"])
        for path in ["SRC/file.SWIFT", "src/./temp/../File.swift/", "src/", ""] { try refuses("scope overlap " + path) { _ = try claim([path],owner:"claude",room:"Room B") } }
        do { _ = try claim(["src/File.swift"],owner:"claude",room:"Room B") } catch { try check(error.localizedDescription.contains("Codex") && error.localizedDescription.contains("Room A"),"plain refusal names holder room and teammate") }
        try refuses("two Projects with different folder IDs share source claims") { _ = try claim(["src/File.swift"],owner:"claude",room:"Room C",project:"Project B") }
        let worktree = root.appendingPathComponent("git-worktree");try await git(["worktree","add","-qb","synthetic-branch",worktree.path])
        let otherSource = try await claims.source(worktree)
        try check(source.repository == otherSource.repository,"Git private worktrees share common repository identity")
        try refuses("worktree cannot evade claim") { _ = try claim(["src/file.swift"],owner:"claude",room:"Room D",source:otherSource) }
        let clone = root.appendingPathComponent("private-clone");try await git(["clone","-q",repo.path,clone.path]);try claims.alias(clone,source:source)
        let alias = try await claims.source(clone);try check(alias.repository == source.repository,"host-provenance private clone retains source identity")
        try refuses("private clone cannot evade original claim") { _ = try claim(["src/file.swift"],owner:"claude",room:"Room D",source:alias) }
        try claims.complete(fence(first),status:"review",confirmed:true)
        let folder = try claim(["src/"])
        try refuses("claimed folder contains requested file") { _ = try claim(["src/new.swift"],owner:"claude",room:"Room B") }
        try claims.complete(fence(folder),status:"review",confirmed:true)
        try refuses("scope escape") { _ = try claim(["../outside"]) }
        try fm.createSymbolicLink(at:repo.appendingPathComponent("link"),withDestinationURL:repo.appendingPathComponent("src"))
        for path in ["link/File.swift", "LINK/../different"] { try refuses("symbolic link " + path) { _ = try claim([path]) } }
        try refuses("folder scope refuses a nested symbolic link") { _ = try claim([""]) }
        try fm.linkItem(at:repo.appendingPathComponent("src/File.swift"),to:repo.appendingPathComponent("hard"))
        try refuses("folder scope refuses a nested hard link") { _ = try claim(["src"]) }
        try refuses("hard link") { _ = try claim(["hard"]) }
        let linkedRoot = root.appendingPathComponent("linked-root");try fm.createSymbolicLink(at:linkedRoot,withDestinationURL:repo)
        do { _ = try await claims.source(linkedRoot);throw nativeFailure("linked root accepted") } catch { try check(error.localizedDescription.contains("linked"),"linked source refused") }
        // Separate processes, independent instances and simultaneous arrival at one lock.
        for round in 0..<4 {
            let gate = root.appendingPathComponent("gate-\(round)");var processes:[Process] = []
            for (agent,room) in [("codex","Race A"),("claude","Race B")] {
                let p = Process();p.executableURL = URL(fileURLWithPath:arguments[0]);p.arguments = ["race",claims.root.path,source.repository,repo.path,gate.path,agent,"race\(round).txt",UUID().uuidString,room];try p.run();processes.append(p)
            }
            try Data().write(to:gate);for p in processes { p.waitUntilExit() }
            try check(processes.map(\.terminationStatus).sorted() == [0,3],"cross-process concurrent race \(round): exactly one succeeds")
            let winner = try claims.tasks().first {$0.paths == ["race\(round).txt"]}!
            try claims.complete(fence(winner),status:"review",confirmed:true)
        }
        // Atomic transfer, fenced by generation rather than teammate string alone.
        let old = try claim(["handoff.txt"]);try claims.complete(fence(old),status:"review",confirmed:true)
        let handed = try claims.handoff(old.id,owner:"codex",room:"Room A",to:"claude",toRoom:"Room B",toRoomName:"Room B")
        try refuses("handoff never leaves an unclaimed scope") { _ = try claim(["handoff.txt"],owner:"eve",room:"Room C") }
        let next = try claims.begin(owner:"claude",folder:"different-folder",title:"Continue",paths:["handoff.txt"],source:source,project:"Project B",room:"Room B",roomName:"Room B",worker:"next",taskID:handed.id)
        try check(try !claims.complete(fence(old),status:"review",confirmed:true),"late old-owner completion is fenced")
        try claims.observe(fence(old),status:"active",workspace:"old")
        try check(try claims.tasks().first {$0.id == next.id}!.owner == "claude" && claims.tasks().first {$0.id == next.id}!.reservesPaths,"late old receipt cannot release or change new owner")
        try claims.complete(fence(next,"next"),status:"review",confirmed:true)
        try check(try !claims.complete(fence(next,"next"),status:"review",confirmed:true),"duplicate completion is a no-op")
        try check(try claims.tasks().first {$0.id == next.id}!.releaseCount == 1,"new generation releases exactly once")
        try refuses("finished worker cannot resurrect a claim") { try claims.retain(fence(next,"next"),worker:"replay") }
        try refuses("old worker cannot dispatch after handoff") { try claims.requireWorker(fence(old)) }
        let unordered = try claim(["unordered.txt"])
        try claims.retain(fence(unordered),worker:"job:unordered")
        try claims.complete(.init(task:unordered.id,generation:unordered.generation!,worker:"job:unordered"),status:"stopped",confirmed:true)
        try claims.complete(fence(unordered),status:"review",confirmed:true)
        try check(try claims.tasks().first {$0.id == unordered.id}!.status == "stopped","late foreground finish cannot relabel a stopped job as successful")
        let normal = try claim(["normal.txt"]);try claims.complete(fence(normal),status:"review",confirmed:true)
        try check(try claims.tasks().first {$0.id == normal.id}!.status == "review","normal completion remains successful")
        let rebuildOrigin = try claim(["rebuild.txt"]);try claims.complete(fence(rebuildOrigin),status:"review",confirmed:true)
        let rebuildID = UUID();try claims.retainJob(fence(rebuildOrigin),id:rebuildID)
        try claims.requireJob(fence(rebuildOrigin),id:rebuildID)
        let rebuilt = try claims.tasks().first {$0.workers?["job:"+rebuildID.uuidString.lowercased()] != nil}!
        try check(rebuilt.id != rebuildOrigin.id && rebuilt.generation != rebuildOrigin.generation,"explicit rebuild acquires a fresh claim without resurrecting the finished claim")
        try check(try !claims.complete(fence(rebuildOrigin),status:"review",confirmed:true) && claims.tasks().first {$0.id == rebuilt.id}!.reservesPaths,"late original completion cannot release rebuilt job")
        try claims.completeJob(rebuildID,confirmed:true,status:"review")
        try check(try claims.tasks().first {$0.id == rebuilt.id}!.releaseCount == 1,"rebuilt job releases once")
        let abandoned = Process();abandoned.executableURL = URL(fileURLWithPath:arguments[0]);abandoned.arguments = ["abandon",claims.root.path,source.repository,repo.path,"unused","codex","uncertain.txt","Project A","Crashed room"];try abandoned.run();abandoned.waitUntilExit();try check(abandoned.terminationStatus == 0,"uncertain job persisted before process exit")
        let metadata = try JSONSerialization.jsonObject(with:Data(contentsOf:claims.root.appendingPathComponent("uncertain-job.json"))) as! [String:String]
        let project = UUID(uuidString:metadata["project"]!)!, room = UUID(uuidString:metadata["room"]!)!, job = UUID(uuidString:metadata["job"]!)!
        let storage = try await BackgroundWorkStorageSession.open(directory:try ledgerDirectory(claims),projectID:project,conversationID:room)
        let coordinator = HostExecutionCoordinator(directory:claims.root.appendingPathComponent("uncertain-ownership"))
        var redispatched = false
        let execution = HostBackgroundExecution(coordinator:coordinator,resolve:{ _ in .init(executionRoot:repo,conflictRoot:repo) },cancel:{_ in},join:{_ in .unconfirmed(reason:"No new proof after restart")})
        let restoredHost = try await HostBackgroundJobService.open(storage:storage,execution:execution,authorize:{_ in false},execute:{_ in redispatched = true;return .completed(checkpoint:"unexpected",summary:"unexpected")})
        try check(restoredHost.snapshot(job)?.state == .needsReview && !redispatched,"real durable job host restarts uncertain job as Needs review without redispatch")
        let reopened = RepositoryClaims(root:claims.root)
        let recovery = try reopened.tasks().first {$0.paths == ["uncertain.txt"]}!
        try check(recovery.status == "recovery" && recovery.reservesPaths,"restart keeps an uncertain worker recovery hold")
        try refuses("restart never silently frees the uncertain file") { _ = try claim(["uncertain.txt"],owner:"claude",room:"New room") }
        let visibleProject = UUID()
        try claims.bind(project:visibleProject.uuidString.lowercased(),sources:[source])
        let board = WorkspaceTaskBoard(registry:claims.root,projectID:visibleProject,roomID:UUID(),roomName:"Other room")
        try check(try board.json().contains { $0["id"] as? String == recovery.id && $0["readOnly"] as? Bool == true },"other room sees active recovery claim read-only")
        let unrelated = try claims.begin(owner:"eve",folder:"unrelated",title:"Unrelated Project task",paths:["elsewhere.txt"],source:.init(repository:"different-repository",root:repo.path),project:"Other Project",room:"Unrelated room",roomName:"Unrelated room",worker:"fg",taskID:nil)
        try check(try !board.tasks().contains {$0.id == unrelated.id},"read-only board excludes unrelated repositories and Projects")
        try claims.complete(fence(unrelated),status:"review",confirmed:true)
        let again = RepositoryClaims(root:claims.root)
        try check(try again.tasks().filter {$0.id == recovery.id}.count == 1 && again.tasks().first {$0.id == next.id}!.reservesPaths == false,"repeated recovery neither duplicates nor resurrects claims")
        try await slowStop(root:root,claims:claims,source:source)
        print("PASS: \(count) shared repository claim checks; synthetic executors only, no providers")
    }
    static func ledgerDirectory(_ claims: RepositoryClaims) throws -> URL {
        let directory = claims.root.appendingPathComponent("uncertain-ledger")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        return try NativeTemporaryDirectory.canonical(directory)
    }
    @MainActor static func abandon(claims:RepositoryClaims,task:WorkspaceTask,source:RepositoryClaimSource) async throws {
        let project = UUID(), room = UUID(), job = UUID()
        let storage = try await BackgroundWorkStorageSession.open(directory:try ledgerDirectory(claims),projectID:project,conversationID:room)
        let coordinator = HostExecutionCoordinator(directory:claims.root.appendingPathComponent("uncertain-ownership"))
        let execution = HostBackgroundExecution(coordinator:coordinator,resolve:{_ in .init(executionRoot:URL(fileURLWithPath:source.root),conflictRoot:URL(fileURLWithPath:source.root))},cancel:{_ in},join:{_ in .unconfirmed(reason:"Synthetic exit evidence deliberately unavailable")},didJoin:{context,exit,status in try claims.completeJob(context.item.id,confirmed:exit.permitsRelease,status:status)})
        let host = try await HostBackgroundJobService.open(storage:storage,execution:execution,authorize:{_ in true},execute:{_ in .completed(checkpoint:"Synthetic executor returned",summary:"Physical exit deliberately uncertain")},retainClaim:{ request in try claims.retainJob(fence(task),id:request.operationID) })
        _ = try await host.submit(.init(operationID:job,scope:.init(projectID:project,conversationID:room,workspaceID:UUID(),agentID:"codex",sourceRevision:String(repeating:"a",count:40)),workDescription:"Uncertain synthetic job",limits:.init(totalSteps:1,stepsPerSlice:1)))
        try claims.complete(fence(task),status:"review",confirmed:true)
        let deadline = Date().addingTimeInterval(15)
        while host.snapshot(job)?.state != .needsReview { guard Date()<deadline else { throw nativeFailure("uncertain job did not reach recovery") };try await Task.sleep(for:.milliseconds(20)) }
        guard !(try await host.heldPhysicalOperations()).isEmpty else { throw nativeFailure("uncertain physical hold missing") }
        try JSONSerialization.data(withJSONObject:["project":project.uuidString,"room":room.uuidString,"job":job.uuidString]).write(to:claims.root.appendingPathComponent("uncertain-job.json"))
        // Deliberate process exit without shutdown: parent reopens the actual ledger.
    }
    @MainActor static func slowStop(root:URL,claims:RepositoryClaims,source:RepositoryClaimSource) async throws {
        let task = try claims.begin(owner:"codex",folder:"source",title:"Slow writer",paths:["slow.txt"],source:source,project:"Project A",room:"Slow room",roomName:"Slow room",worker:"fg",taskID:nil)
        let job = UUID();try claims.retain(fence(task),worker:"job:"+job.uuidString.lowercased());try claims.complete(fence(task),status:"review",confirmed:true)
        let output = root.appendingPathComponent("writes.txt"), release = root.appendingPathComponent("release-writer")
        let coordinator = HostExecutionCoordinator(directory:root.appendingPathComponent("ownership"))
        var stopped = false, joined = false
        let execution = HostBackgroundExecution(coordinator:coordinator,resolve:{ _ in .init(executionRoot:URL(fileURLWithPath:source.root),conflictRoot:URL(fileURLWithPath:source.root)) },cancel:{ _ in stopped = true },join:{ _ in joined ? .verified(evidence:"Synthetic writer process was awaited to exit") : .unconfirmed(reason:"Writer still alive") },didJoin:{ context,exit,status in try claims.completeJob(context.item.id,confirmed:exit.permitsRelease,status:"stopped") })
        let item = BackgroundWorkItem(id:job,scope:.init(projectID:UUID(),conversationID:UUID(),workspaceID:UUID(),agentID:"codex",sourceRevision:String(repeating:"a",count:40)),sessionID:UUID(),title:"Slow writer",limits:.init(totalSteps:1,stepsPerSlice:1))
        let context = BackgroundWorkContext(item:item,stepID:UUID(),mayPerformOperation:{true})
        let running = Task { @MainActor in
            try await execution.execute(context,authorize:{ _ in true },dispatch:{ _ in
                let result = try await NativeProcess.run(executable:"/bin/bash",arguments:["-c","while [ ! -f \"$2\" ]; do /usr/bin/printf x >> \"$1\"; /bin/sleep 0.01; done","fixture",output.path,release.path],directory:root,environment:["PATH":"/usr/bin:/bin"])
                joined = result.exitCode == 0;return .completed(checkpoint:"Synthetic process exited",summary:"Synthetic")
            },willDispatch:{})
        }
        let deadline = Date().addingTimeInterval(15)
        while !FileManager.default.fileExists(atPath:output.path) { guard Date()<deadline else { throw nativeFailure("writer did not start") };try await Task.sleep(for:.milliseconds(20)) }
        execution.requestStop(job);try claims.stoppingJob(job)
        let before = (try Data(contentsOf:output)).count;try await Task.sleep(for:.milliseconds(100));let after = (try Data(contentsOf:output)).count
        try check(stopped && after > before && !joined,"Stop requested while actual worker continues writing")
        try refuses("claim retained while stopped worker can still write") { _ = try claims.begin(owner:"claude",folder:"other",title:"Collision",paths:["slow.txt"],source:source,project:"Project B",room:"Other room",roomName:"Other room",worker:"fg",taskID:nil) }
        try Data().write(to:release);_ = try await running.value
        try check(try joined && claims.tasks().first {$0.id == task.id}!.reservesPaths == false,"claim releases only after actual worker join and host exit proof")
        try claims.completeJob(job,confirmed:true,status:"stopped")
        try check(try claims.tasks().first {$0.id == task.id}!.releaseCount == 1,"foreground finish plus job finish plus retry release once")
    }
}
