import Foundation
import AppKit
import Darwin

@MainActor final class UpgradeTransport: NativeAgentTransport {
    static var folder = ""
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var pendingWrite: String?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {let value = saved ?? ProviderIdentity(id:"synthetic-upgrade-"+UUID().uuidString,started:false);identity = value;return value}
    func send(text:String,requestID:String,attachments:[Attachment],capabilities:String) async throws {
        var result = "Synthetic upgrade work accepted."
        if text.hasPrefix("TRUSTED STAGING HOST RESULT") {
            if text.contains("\"ok\":false") {result = "Synthetic work refused by the host."}
            else if let path = pendingWrite {
                pendingWrite = nil
                result = "<<WORK_PROJECT " + (try nativeJSON(["action":"write","path":path,"content":"Synthetic work after upgrade.\n","expectedSha256":NSNull()])) + ">>"
            }
        } else if let range = text.range(of:NativeRoom.currentRequestHeader,options:.backwards) {
            let request = text[range.upperBound...].trimmingCharacters(in:.whitespacesAndNewlines).components(separatedBy:"\n").first ?? ""
            if request.hasPrefix("UPGRADE:") {
                pendingWrite = String(request.dropFirst(8))
                result = "<<WORK_PROJECT " + (try nativeJSON(["action":"begin","folderId":Self.folder,"path":"Repo","paths":[String(request.dropFirst(8))],"taskTitle":"New work after upgrade"])) + ">>"
            }
        }
        eventHandler?(.delta(result));eventHandler?(.finished(status:"completed",message:nil))
    }
    func stop() async throws {eventHandler?(.finished(status:"interrupted",message:nil))}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {throw nativeFailure("Synthetic provider only")}
}

@main struct LegacyClaimMigrationTests {
    static var checks = 0
    static func check(_ value: @autoclosure () throws -> Bool,_ label:String) throws {guard try value() else {throw nativeFailure("FAIL "+label)};checks += 1;print("PASS "+label)}
    static func refuses(_ label:String,_ body:() throws -> Void) throws {do {try body()} catch {checks += 1;print("PASS "+label+": "+error.localizedDescription);return};throw nativeFailure("FAIL accepted "+label)}
    struct Fixture {
        let root: URL, stage: WorkspaceEnvironment, workspace: ConversationWorkspace, source: URL
        var storage: URL {stage.library.appendingPathComponent("Team Workspaces/staging")}
        var jobs: URL {stage.library.appendingPathComponent("Background Jobs/staging")}
        var registry: URL {RepositoryClaims.directory(stage)}
        var contexts: [LegacyClaimMigration.Room] {workspace.conversations.map {room in
            let project = workspace.projects.first {$0.id == room.projectID}!
            return .init(id:room.id,projectID:room.projectID,name:room.title,grants:project.folders!.map {.init(id:$0.id.uuidString.lowercased(),name:$0.name,root:URL(fileURLWithPath:$0.path))},cards:room.backgroundJobs ?? [])
        }}
    }
    static func load(_ root:URL) throws -> Fixture {
        let workspace = try JSONDecoder().decode(ConversationWorkspace.self,from:Data(contentsOf:root.appendingPathComponent("library/workspace.json")))
        let stage = WorkspaceEnvironment(staging:true,library:root.appendingPathComponent("Stage"))
        return .init(root:root,stage:stage,workspace:workspace,source:URL(fileURLWithPath:workspace.projects[0].folders![0].path).appendingPathComponent("Repo"))
    }
    @MainActor static func seed(_ root:URL,rooms:Int = 24,history:Int = 12,receipts:Bool = true,holds:Bool = true) async throws -> Fixture {
        let files = FileManager.default, stage = WorkspaceEnvironment(staging:true,library:root.appendingPathComponent("Stage"))
        var grant = stage.sources.appendingPathComponent("Granted"), source = grant.appendingPathComponent("Repo")
        try files.createDirectory(at:source,withIntermediateDirectories:true)
        grant = grant.standardizedFileURL.resolvingSymlinksInPath();source = source.standardizedFileURL.resolvingSymlinksInPath()
        try Data("synthetic baseline\n".utf8).write(to:source.appendingPathComponent("baseline.txt"))
        for args in [["init","-q"],["add","."],["-c","user.name=Synthetic","-c","user.email=fixture@example.com","-c","commit.gpgsign=false","commit","-qm","Synthetic old library source"]] {
            let result = try await NativeProcess.run(executable:"/usr/bin/git",arguments:args,directory:source,environment:["PATH":"/usr/bin:/bin","GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1"])
            guard result.exitCode == 0 else {throw nativeFailure(result.stderr)}
        }
        var project = Project();project.name = "Synthetic existing Project";project.participants = ["codex","claude"];project.trustedStaging = true
        project.folders = [ProjectFolder(name:"Existing source",path:grant.path,bookmark:try grant.bookmarkData(),builderAllowed:true)]
        let folder = project.folders![0].id.uuidString.lowercased(), storage = stage.library.appendingPathComponent("Team Workspaces/staging")
        var conversations: [Conversation] = []
        let sharedOldID = UUID().uuidString.lowercased()
        for index in 0..<rooms {
            var room = Conversation();room.projectID = project.id;room.title = "Existing room \(index+1)";room.roomMembers = ["codex"];room.recipient = "codex";room.draft = "Synthetic unsent draft \(index+1)"
            for line in 0..<8 {room.messages.append(Message(author:line%2 == 0 ? "Jason" : "Codex",text:"Synthetic saved message \(index):\(line)",state:"completed"))}
            let directory = storage.appendingPathComponent(room.id.uuidString.lowercased());try files.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            var tasks: [WorkspaceTask] = []
            func old(_ path:String,status:String,owner:String = "codex",uncertain:Bool = false,final:Bool = true,job:Bool = false,verified:Bool = true,saveReceipt:Bool = true) throws -> WorkspaceTask {
                var task = WorkspaceTask(title:"Old \(status) task \(index):\(tasks.count)",folderID:folder,paths:["Repo/"+path],owner:owner);task.status = status
                if saveReceipt && (receipts || status != "review") {
                    let id = UUID();task.workspaceID = id.uuidString
                    let run = directory.appendingPathComponent(owner).appendingPathComponent(id.uuidString);try files.createDirectory(at:run,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                    var receipt: [String:Any] = ["id":id.uuidString,"owner":owner,"status":status,"sourcePath":source.path,"sourceGrant":["id":folder,"root":grant.path],"sourceUnchanged":true,"task":task.title,"branch":"silkwire/"+id.uuidString,"diff":"","steps":[]]
                    if final {receipt["finishedAt"] = "2026-11-01T00:00:00Z"}
                    if verified {receipt["physicalExitConfirmed"] = true}
                    if uncertain {receipt["physicalExitUnconfirmed"] = true}
                    if path == "save-hold.txt" {receipt["receiptSaveFailed"] = true}
                    try JSONSerialization.data(withJSONObject:receipt,options:[.sortedKeys]).write(to:run.appendingPathComponent("receipt.json"))
                    if job {
                        var item = BackgroundWorkItem(id:UUID(),scope:.init(projectID:project.id,conversationID:room.id,workspaceID:id,agentID:owner,sourceRevision:String(repeating:"a",count:40)),sessionID:UUID(),title:"Old uncertain background job",limits:.init(totalSteps:1,stepsPerSlice:1))
                        item.state = .paused;item.pause = .reconciliation;item.attempts = 1;item.pendingStepID = UUID();item.hostRevision = 3;item.hostState = .needsReview
                        let snapshot = try JSONSerialization.jsonObject(with:JSONEncoder().encode(BackgroundWorkSnapshot(version:1,items:[item])))
                        let ledger = stage.library.appendingPathComponent("Background Jobs/staging/"+room.id.uuidString.lowercased()+"/ledger");try files.createDirectory(at:ledger,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                        try JSONSerialization.data(withJSONObject:["version":1,"projectID":project.id.uuidString,"conversationID":room.id.uuidString,"snapshot":snapshot],options:[.sortedKeys]).write(to:ledger.appendingPathComponent("background-work.json"))
                        var card = BackgroundJobCard(id:item.id,agent:owner,title:item.title,originRequestID:"old-request",work:"{}",workspaceID:id);card.phase = .needsReview;card.physicalHold = "Old exit is uncertain";room.backgroundJobs = [card]
                    }
                }
                return task
            }
            for n in 0..<history {tasks.append(try old("finished/room-\(index)-\(n).txt",status:"review"))}
            if holds {
                switch index {
                case 0: var task = try old("conflict.txt",status:"active",final:false);task.id = sharedOldID;tasks.append(task)
                case 1: var task = try old("CONFLICT.txt",status:"working",owner:"claude",final:false);task.id = sharedOldID;tasks.append(task)
                case 2: tasks.append(try old("uncertain-hold.txt",status:"review",uncertain:true))
                case 3: tasks.append(try old("background-hold.txt",status:"review",job:true))
                case 4: tasks.append(try old("stopping-hold.txt",status:"stopped",final:false))
                case 5: tasks.append(try old("save-hold.txt",status:"review"))
                case 6: tasks.append(try old("unproved-finished.txt",status:"review",verified:false))
                case 7: tasks.append(try old("unproved-done.txt",status:"done",verified:false,saveReceipt:false))
                default: break
                }
            }
            try JSONEncoder().encode(tasks).write(to:directory.appendingPathComponent("task-board.json"));conversations.append(room)
        }
        let library = root.appendingPathComponent("library");try files.createDirectory(at:library,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        var workspace = ConversationWorkspace(activeID:conversations[0].id,conversations:conversations,projects:[project]);workspace.environment = "staging";workspace.preferences.backgroundRoom = true
        try JSONEncoder().encode(workspace).write(to:library.appendingPathComponent("workspace.json"))
        return .init(root:root,stage:stage,workspace:workspace,source:source)
    }
    @MainActor static func migrate(_ fixture:Fixture,crash:String? = nil) async throws {
        var armed = false
        // Initialize the existing claim journal before injecting migration-boundary crashes.
        let initial = RepositoryClaims(root:fixture.registry);try initial.transaction {_ in}
        let claims = RepositoryClaims(root:fixture.registry,saveBoundary:{ point in
            if armed && crash == point.rawValue {_exit(point == .beforeReplace ? 93 : 94)}
        })
        try await LegacyClaimMigration(claims:claims,storage:fixture.storage,jobs:fixture.jobs,rooms:fixture.contexts,boundary:{point in
            switch point {
            case .barrierSaved: if crash == "barrier" {_exit(91)}
            case .preparedBoard(let index): if crash == "prepared" && index == 2 {_exit(92)}
            case .beforeCommit: armed = true
            default: break
            }
        }).run()
    }
    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "crash" {try await migrate(load(URL(fileURLWithPath:CommandLine.arguments[2])),crash:CommandLine.arguments[3]);throw nativeFailure("crash boundary was not reached")}
        let files = FileManager.default, parent = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Silkwire-ClaimsUpgrade-"+UUID().uuidString)
        try files.createDirectory(at:parent,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]);let root = try NativeTemporaryDirectory.canonical(parent)
        print("Upgrade evidence: "+root.path)
        let fixture = try await seed(root.appendingPathComponent("main"))
        let originals = try LegacyClaimMigration.boards(in:fixture.storage).map {($0.path.path,$0.digest)}
        let coordinator = HostExecutionCoordinator(directory:root.appendingPathComponent("physical"))
        let wiring = BackgroundJobDesk.Wiring(host:{_ in throw BackgroundWorkError.unavailable},scope:{_,_,_ in throw BackgroundWorkError.unavailable},ownership:coordinator,verifyForegroundExit:{_ in .verified(evidence:"Synthetic upgrade fixture: no provider or command executed; host Git operations were awaited")})
        let store = ConversationStore(directory:fixture.root.appendingPathComponent("library"),transportFactory:{_,_ in UpgradeTransport()},environment:.init(staging:true,library:fixture.root.appendingPathComponent("library")),workspaceSandbox:fixture.stage,backgroundJobs:wiring)
        try check(store.storageError == nil,"real-shaped existing library opens without resetting rooms")
        try await store.ensureLegacyClaimMigration()
        let claims = RepositoryClaims(root:fixture.registry), tasks = try claims.tasks()
        try check(tasks.count == 296 && tasks.filter {$0.legacyHistory == true}.count == 288 && tasks.filter(\.reservesPaths).count == 8,"288 proved-finished tasks are read-only history; eight unfinished, uncertain or unproved records become holds")
        try check(tasks.filter {$0.reservesPaths}.allSatisfy {$0.status == "recovery"},"Stop-requested, missing final receipt, uncertain exit/save and background work remain held")
        let pair = tasks.filter {$0.paths == ["conflict.txt"] && $0.reservesPaths}
        try check(pair.count == 2 && pair[0].id != pair[1].id && Set(pair.compactMap {$0.legacyOrigin?.taskID}).count == 1,"overlapping boards preserve both records even when their old task IDs match")
        let board = store.taskBoard(fixture.workspace.conversations[2].id), rows = try board.json()
        try check(rows.filter {($0["conflict"] as? String ?? "").contains("Both records are preserved")}.count == 2,"board plainly labels both conflicting records without choosing an owner")
        let source = try await claims.source(fixture.source)
        do {_ = try claims.begin(owner:"codex",folder:"fixture",title:"Conflict",paths:["conflict.txt"],source:source,project:fixture.workspace.projects[0].id.uuidString.lowercased(),room:"new",roomName:"New room",worker:"fg",taskID:nil);throw nativeFailure("conflict accepted")}
        catch {try check(error.localizedDescription.contains("Existing room 1") && error.localizedDescription.contains("Existing room 2") && error.localizedDescription.contains("Codex") && error.localizedDescription.contains("Claude"),"conflict refusal names BOTH rooms and teammates")}
        for path in ["uncertain-hold.txt","background-hold.txt","stopping-hold.txt","save-hold.txt","unproved-finished.txt","unproved-done.txt"] {try refuses("new work cannot bypass recovery hold "+path) {_ = try claims.begin(owner:"codex",folder:"fixture",title:"Blocked",paths:[path],source:source,project:"P",room:"new",roomName:"New room",worker:"fg",taskID:nil)}}
        let history = tasks.first {$0.legacyHistory == true}!
        try check(try store.taskBoard(UUID(uuidString:history.roomID!)!).json().first {$0["id"] as? String == history.id}? ["readOnly"] as? Bool == true,"finished history is read-only even in its owning room")
        try refuses("history cannot be handed off or reactivated") {_ = try claims.handoff(history.id,owner:history.owner,room:history.roomID!,to:"claude")}
        let historyRoom = fixture.workspace.conversations[0].id.uuidString.lowercased()
        let archive = try claims.transaction {$0.legacyHistory![historyRoom]![0]}
        let historyFile = try NativeTemporaryDirectory.canonical(fixture.registry).appendingPathComponent("Legacy History/"+archive.digest+".json")
        let aside = historyFile.appendingPathExtension("unavailable")
        try files.moveItem(at:historyFile,to:aside)
        let warningRows = try store.taskBoard(fixture.workspace.conversations[0].id).json()
        try check(warningRows.contains { !($0["historyWarning"] as? String ?? "").isEmpty } && warningRows.filter { !($0["conflict"] as? String ?? "").isEmpty }.count == 2,"unavailable finished history shows a warning without hiding active conflicts")
        let fresh = try claims.begin(owner:"codex",folder:"fixture",title:"History does not block",paths:["history-warning-test.txt"],source:source,project:"P",room:"new",roomName:"New room",worker:"fg",taskID:nil)
        try check(fresh.reservesPaths,"finished-history read failure cannot block non-overlapping admission")
        try claims.complete(.init(task:fresh.id,generation:fresh.generation!,worker:"fg"),status:"review",confirmed:true)
        try files.moveItem(at:aside,to:historyFile)
        try check(store.conversations.count == 24 && store.conversations.allSatisfy {store.savedConversation($0.id)?.messages.count == 8},"migration preserves every existing room and saved message")
        try check(fixture.workspace.conversations.allSatisfy {old in store.savedConversation(old.id)?.draft == old.draft},"migration preserves all existing unsent drafts")
        UpgradeTransport.folder = fixture.workspace.projects[0].folders![0].id.uuidString.lowercased()
        func wait(_ label:String,_ test:() -> Bool) async throws {let end = Date().addingTimeInterval(45);while !test() {guard Date()<end else {throw nativeFailure("Timeout "+label+": "+store.status)};try await Task.sleep(for:.milliseconds(25))}}
        for (index,room) in fixture.workspace.conversations.enumerated() {
            try await wait("switch") {store.conversation.id == room.id || store.selectConversation(room.id,reconnect:false)}
            store.connect();try await wait("connect") {!store.connecting && store.seats["codex"]?.state == "connected"}
            store.conversation.draft = "UPGRADE:post-upgrade-room-\(index).txt";try check(store.canSend,"room \(index+1) accepts a new non-overlapping request immediately after upgrade")
            store.send();try await wait("new work finishes") {!store.busy && store.trustedReceipts.values.contains {$0["task"] as? String == "UPGRADE:post-upgrade-room-\(index).txt" && $0["finishedAt"] != nil}}
            try check(try claims.tasks(room:room.id.uuidString.lowercased()).contains {$0.title == "New work after upgrade" && $0.legacyOrigin == nil && !$0.reservesPaths},"room \(index+1) completed a real new private workspace through the normal app handlers")
            try check(store.trustedReceipts.values.contains {($0["diff"] as? String ?? "").contains("Synthetic work after upgrade.")},"room \(index+1) wrote its assigned non-overlapping file after upgrade")
        }
        try check(try claims.tasks().filter {$0.legacyOrigin != nil && $0.reservesPaths}.count == 8,"new disjoint writes never release any of the eight old recovery holds")
        store.shutdown();_ = await store.saveDurably()
        try check(try LegacyClaimMigration.boards(in:fixture.storage).map(\.digest) == originals.map {$0.1},"old board bytes are never changed or deleted")
        let before = Set(try claims.tasks().map(\.id));try await migrate(fixture)
        try check(try Set(claims.tasks().map(\.id)) == before,"retry after success neither duplicates history nor resurrects/replaces holds")
        for (mode,exitCode) in [("barrier",91),("prepared",92),("beforeReplace",93),("afterReplace",94)] {
            let crash = try await seed(root.appendingPathComponent("crash-"+mode),rooms:8,history:4)
            let child = Process();child.executableURL = URL(fileURLWithPath:CommandLine.arguments[0]);child.arguments = ["crash",crash.root.path,mode];try child.run();child.waitUntilExit()
            try check(child.terminationStatus == exitCode,"actual process crash at migration boundary "+mode)
            let registry = RepositoryClaims(root:crash.registry), raw = try registry.transaction {$0}
            if !(raw.legacyPending ?? [:]).isEmpty {try refuses("partial migration fences ALL new claims before retry") {_ = try registry.begin(owner:"codex",folder:"f",title:"Too early",paths:["new.txt"],source:source,project:"P",room:"new",roomName:"New room",worker:"fg",taskID:nil)}}
            try await migrate(crash);let recovered = try registry.tasks();try await migrate(crash)
            try check(recovered.count == 40 && recovered.filter(\.reservesPaths).count == 8 && Set(recovered.map(\.id)).count == recovered.count,"crash-and-retry preserves every history row and hold exactly once: "+mode)
            try check(try Set(registry.tasks().map(\.id)) == Set(recovered.map(\.id)),"second retry is idempotent: "+mode)
        }
        let large = try await seed(root.appendingPathComponent("large-history"),rooms:64,history:72,holds:false);try await migrate(large)
        let largeClaims = RepositoryClaims(root:large.registry), largeSource = try await largeClaims.source(large.source)
        try check(try largeClaims.tasks().count == 4608 && largeClaims.transaction {$0.tasks.isEmpty},"4,608 finished tasks do not consume live claim-ledger slots")
        for room in large.workspace.conversations {_ = try largeClaims.begin(owner:"codex",folder:"f",title:"New non-overlapping work",paths:["new/"+room.id.uuidString+".txt"],source:largeSource,project:room.projectID!.uuidString.lowercased(),room:room.id.uuidString.lowercased(),roomName:room.title,worker:"fg",taskID:nil)}
        try check(try largeClaims.tasks().filter(\.reservesPaths).count == 64,"all 64 rooms with large finished histories admit disjoint new work")
        try JSONSerialization.data(withJSONObject:["checks":checks,"passed":true,"mainRooms":24,"finishedHistory":288,"recoveryHolds":8,"largeHistory":4608,"largeRooms":64,"crashModes":["barrier","prepared","beforeReplace","afterReplace"],"realProviders":false],options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("result.json"))
        print("PASS: \(checks) legacy upgrade checks; synthetic providers only")
    }
}
