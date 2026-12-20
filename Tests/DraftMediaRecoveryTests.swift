import Foundation
import Darwin

private struct DraftCrashMedia: LibraryMedia {
    let inner: FolderMedia, marker: URL, pauseAfterMedia: Bool
    func store(_ data: Data) throws -> String {
        let sha = try inner.store(data)
        if pauseAfterMedia { try Data("media durable".utf8).write(to:marker,options:.atomic); while true { usleep(10_000) } }
        return sha
    }
    func load(_ sha256: String) throws -> Data { try inner.load(sha256) }
}
private struct DraftWrongNameMedia: LibraryMedia {
    let inner: FolderMedia
    func store(_ data: Data) throws -> String { _ = try inner.store(data);return String(repeating:"0",count:64) }
    func load(_ sha256: String) throws -> Data { try inner.load(sha256) }
}
private final class DraftReadProbe: LibraryMedia {
    var loads=0
    let data:Data
    init(_ data:Data) {self.data=data}
    func store(_ data:Data) throws -> String {FolderMedia.digest(data)}
    func load(_ sha256:String) throws -> Data {loads+=1;return data}
}
@MainActor private final class DraftRecoveryTransport: NativeAgentTransport {
    static var sends=0
    var eventHandler: ((NativeAgentEvent)->Void)?, identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { let v=saved ?? ProviderIdentity(id:UUID().uuidString,started:false);identity=v;return v }
    func send(text:String,requestID:String,attachments:[Attachment],capabilities:String) async throws { Self.sends+=1;throw nativeFailure("Unexpected automatic draft delivery") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic connection") }
}
@main struct DraftMediaRecoveryTests {
    static let files = FileManager.default
    static func check(_ condition: Bool, _ label: String) throws { guard condition else { throw nativeFailure("FAIL: " + label) };print("PASS " + label) }
    static func same(_ a: ConversationWorkspace, _ b: ConversationWorkspace) throws -> Bool {
        let e=JSONEncoder();e.outputFormatting=[.sortedKeys];return try e.encode(a)==e.encode(b)
    }
    static func payload(_ n: Int) -> Data { Data((0..<(32_768+n)).map { UInt8(truncatingIfNeeded:$0 &* 31+n) }) }
    static func fixture() -> ConversationWorkspace {
        var p=Project();p.name="Synthetic draft media";p.participants=["claude"]
        var rooms:[Conversation]=[]
        for n in 0..<2 {
            var r=Conversation();r.projectID=p.id;r.title="Draft \(n)";r.draft="generation 0"
            r.draftAttachments=[Attachment(name:"draft-\(n).png",mimeType:"image/png",data:payload(0))]
            if n==1 {r.draftAttachments.append(Attachment(name:"distinct-room.png",mimeType:"image/png",data:payload(99)))}
            r.queuedText="legacy queued text";r.queuedAttachments=[Attachment(name:"queued.txt",mimeType:"text/plain",data:Data("queued fixture".utf8))]
            r.messages=[Message(author:"Claude",text:"retained searchable history",state:"completed")];rooms.append(r)
        }
        var w=ConversationWorkspace(activeID:rooms[0].id,conversations:rooms,projects:[p]);w.environment="staging";return w
    }
    static func generation(_ w: ConversationWorkspace, _ n: Int) -> ConversationWorkspace {
        var w=w
        for i in w.conversations.indices { w.conversations[i].draft="generation \(n)";w.conversations[i].draftAttachments[0].data=payload(n) }
        return w
    }
    static func media(_ root: URL) -> FolderMedia { FolderMedia(directory:root.appendingPathComponent("Media")) }
    static func json(_ root: URL) -> URL { root.appendingPathComponent("workspace.json") }
    static func sql(_ root: URL) throws -> SQLiteWorkspacePersister { try SQLiteWorkspacePersister(database:LibraryDatabase(url:root.appendingPathComponent("Library.sqlite")),media:media(root)) }
    static func persist(_ w: ConversationWorkspace, _ root: URL, _ sqlite: Bool) throws {
        if sqlite { try sql(root).persist(w,revision:1) }
        else { try JSONWorkspacePersister(target:json(root),writer:{try $0.write(to:$1,options:.atomic)}).persist(w,revision:1) }
    }
    static func load(_ root: URL, _ sqlite: Bool) throws -> ConversationWorkspace {
        if sqlite { guard let w=try sql(root).load() else { throw nativeFailure("Missing synthetic workspace") };return w }
        return try JSONWorkspacePersister.load(from:json(root))
    }
    static func object(_ data: Data) throws -> [String: Any] { try JSONSerialization.jsonObject(with:data) as! [String:Any] }
    static func rawRooms(_ root: URL, _ sqlite: Bool) throws -> [[String: Any]] {
        if sqlite { return try LibraryDatabase(url:root.appendingPathComponent("Library.sqlite")).rows("SELECT body FROM conversations ORDER BY position").map{try object(Data(($0[0] as! String).utf8))} }
        return try object(Data(contentsOf:json(root)))["conversations"] as! [[String:Any]]
    }
    static func assertReferences(_ root: URL, _ sqlite: Bool) throws {
        for room in try rawRooms(root,sqlite) {
            for a in try DraftAttachmentStorage.attachments(in:room) { try check(a["data"]==nil && (a["mediaSHA256"] as? String).map(FolderMedia.isValidDigest)==true,"room stores only a draft reference (\(sqlite ? "SQLite":"JSON"))") }
        }
    }
    static func crashChild(_ root: URL, _ sqlite: Bool, _ phase: String) throws -> Never {
        let w=try JSONDecoder().decode(ConversationWorkspace.self,from:Data(contentsOf:root.appendingPathComponent("next.json")))
        let marker=root.appendingPathComponent("ready")
        let pause: @Sendable () throws -> Never = { try Data("ready".utf8).write(to:marker,options:.atomic);while true { usleep(10_000) } }
        let backing=DraftCrashMedia(inner:media(root),marker:marker,pauseAfterMedia:phase=="media")
        if sqlite {
            let db=try LibraryDatabase(url:root.appendingPathComponent("Library.sqlite"))
            if phase=="transaction" {
                try db.beginUncommitted()
                for (i,r) in w.conversations.enumerated() {try db.saveConversation(object(JSONEncoder().encode(r)),position:i,media:backing)}
                try pause()
            }
            let persister=try SQLiteWorkspacePersister(database:db,media:backing)
            if phase=="streaming" {
                var n=1
                while true {try persister.persist(generation(w,n),revision:UInt64(n));try Data(String(n).utf8).write(to:root.appendingPathComponent("ack"),options:.atomic);if n==2 {try Data("ready".utf8).write(to:marker,options:.atomic)};n+=1}
            }
            try persister.persist(w,revision:1);try pause()
        } else {
            if phase=="media" {
                for r in w.conversations { _=try DraftAttachmentStorage.store(object(JSONEncoder().encode(r)),media:backing) }
                throw nativeFailure("Media pause did not execute")
            }
            let writer: @Sendable (Data,URL) throws -> Void = { data,target in
                if phase=="transaction" {try data.write(to:root.appendingPathComponent("manifest.partial"));try pause()}
                try data.write(to:target,options:.atomic)
            }
            let persister=JSONWorkspacePersister(target:json(root),writer:writer)
            if phase=="streaming" {
                var n=1
                while true {try persister.persist(generation(w,n),revision:UInt64(n));try Data(String(n).utf8).write(to:root.appendingPathComponent("ack"),options:.atomic);if n==2 {try Data("ready".utf8).write(to:marker,options:.atomic)};n+=1}
            }
            try persister.persist(w,revision:1);try pause()
        }
    }
    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        if let path=ProcessInfo.processInfo.environment["SILKWIRE_DRAFT_CRASH_ROOT"] {
            try crashChild(URL(fileURLWithPath:path),ProcessInfo.processInfo.environment["SILKWIRE_DRAFT_CRASH_SQL"]=="1",ProcessInfo.processInfo.environment["SILKWIRE_DRAFT_CRASH_PHASE"]!)
        }
        let root=try NativeTemporaryDirectory.createWorkspace();defer{FolderMedia.failSync=nil;try? files.removeItem(at:root)}
        let original=fixture()
        // Legacy JSON -> reference manifest -> normal store quit/reopen; same models and bytes.
        for sqlite in [false,true] {
            let dir=root.appendingPathComponent(sqlite ? "sql":"json");try files.createDirectory(at:dir,withIntermediateDirectories:true)
            try persist(original,dir,sqlite)
            try check(try same(load(dir,sqlite),original),"full metadata/order/IDs/queued and draft bytes reopen")
            try assertReferences(dir,sqlite)
            let blobs=(try files.subpathsOfDirectory(atPath:media(dir).directory.path)).filter{FolderMedia.isValidDigest(($0 as NSString).lastPathComponent)}
            try check(blobs.count==3,"identical drafts share one blob; distinct image and queued bytes keep separate blobs")
            try persist(generation(original,1),dir,sqlite)
            try check(try same(load(dir,sqlite),generation(original,1)),"editing bytes publishes the new complete draft")
            let oldRaw=try rawRooms(dir,sqlite)
            let incoming=try object(JSONEncoder().encode(generation(original,2).conversations[0]))
            try check((try? DraftAttachmentStorage.store(incoming,media:DraftWrongNameMedia(inner:media(dir))))==nil,"wrong-name media is refused before publishing a draft reference")
            var bad=oldRaw[0],items=oldRaw[0]["draftAttachments"] as! [[String:Any]]
            items[0]["mediaSHA256"]="../outside";bad["draftAttachments"]=items
            let readProbe=DraftReadProbe(payload(1))
            try check((try? DraftAttachmentStorage.restore(bad,media:readProbe))==nil && readProbe.loads==0,"unsafe draft digest is refused before any media read")
            items=oldRaw[0]["draftAttachments"] as! [[String:Any]];items[0]["mediaByteCount"]=1;bad["draftAttachments"]=items
            try check((try? DraftAttachmentStorage.restore(bad,media:readProbe))==nil,"wrong draft byte count is refused")
            FolderMedia.failSync={ $0.lastPathComponent == "Media" }
            let refused=(try? persist(generation(original,2),dir,sqlite))==nil;FolderMedia.failSync=nil
            try check(refused && NSDictionary(dictionary:["rooms":oldRaw]).isEqual(to:["rooms":try rawRooms(dir,sqlite)]),"media durability failure preserves the previous room manifest")
            let blob=media(dir).url(for:FolderMedia.digest(payload(1)))
            try Data("corrupt synthetic bytes".utf8).write(to:blob)
            try check((try? load(dir,sqlite))==nil,"damaged media fails closed instead of reopening an empty draft")
        }
        let legacy=root.appendingPathComponent("legacy-json");try files.createDirectory(at:legacy,withIntermediateDirectories:true)
        try JSONEncoder().encode(original).write(to:json(legacy))
        try check(try same(JSONWorkspacePersister.load(from:json(legacy)),original),"legacy inline JSON still opens losslessly")
        try persist(original,legacy,false)
        try check((try? JSONDecoder().decode(ConversationWorkspace.self,from:Data(contentsOf:json(legacy))))==nil,"older plain-model JSON reader refuses external media instead of losing attachments")
        var manifest=try object(Data(contentsOf:json(legacy)));manifest["draftMediaVersion"]=2
        try JSONSerialization.data(withJSONObject:manifest).write(to:json(legacy))
        try check((try? JSONWorkspacePersister.load(from:json(legacy)))==nil,"unknown future JSON media format is refused")
        // Convert a legacy format-2 room body on load, with rollback/retry on a failed sync.
        let oldSQL=root.appendingPathComponent("legacy-sql");try files.createDirectory(at:oldSQL,withIntermediateDirectories:true)
        try persist(original,oldSQL,true)
        do {
            let db=try LibraryDatabase(url:oldSQL.appendingPathComponent("Library.sqlite"))
            for r in original.conversations {var body=try object(JSONEncoder().encode(r));body.removeValue(forKey:"messages");try db.run("UPDATE conversations SET body=? WHERE id=?",[try LibraryDatabase.json(body),r.id.uuidString])}
            try db.exec("PRAGMA user_version=2")
        }
        let inlineBefore=try rawRooms(oldSQL,true)
        var legacyFlushes=0
        FolderMedia.failSync={ url in guard url.lastPathComponent == "Media" else {return false};legacyFlushes+=1;return legacyFlushes==3 }
        try check((try? load(oldSQL,true))==nil,"legacy conversion refuses a failed media flush");FolderMedia.failSync=nil
        try check(NSDictionary(dictionary:["rooms":inlineBefore]).isEqual(to:["rooms":try rawRooms(oldSQL,true)]),"failed legacy conversion rolls back all room edits")
        try check(try same(load(oldSQL,true),original),"legacy SQLite conversion retries and preserves every attachment")
        try assertReferences(oldSQL,true)
        // Split Project export must include unsent/queued media, not just message attachments.
        let split=root.appendingPathComponent("split"),exported=root.appendingPathComponent("portable")
        _=try LibraryLayout.importLibrary(JSONEncoder().encode(original),into:split)
        try LibraryLayout.exportProject(original.projects[0].id.uuidString,from:split,to:exported)
        let portable=try LibraryDatabase(url:exported.appendingPathComponent("Library.sqlite")).exportWorkspace(media:FolderMedia(directory:exported.appendingPathComponent("Media")))
        let exportedRooms=portable["conversations"] as! [[String:Any]]
        try check(NSDictionary(dictionary:["rooms":exportedRooms]).isEqual(to:["rooms":try JSONSerialization.jsonObject(with:JSONEncoder().encode(original.conversations))]),"portable Project export carries complete draft/queued media and metadata")
        // A scoped diagnostic copy hydrates only the authorized Project's blobs.
        let scoped=root.appendingPathComponent("scoped-json"),work=root.appendingPathComponent("diagnostic-work")
        try files.createDirectory(at:scoped,withIntermediateDirectories:true);try files.createDirectory(at:work,withIntermediateDirectories:true)
        var both=original;var secondProject=both.projects[0];secondProject.id=UUID();secondProject.name="Other synthetic Project";both.projects.append(secondProject);both.conversations[1].projectID=secondProject.id
        try persist(both,scoped,false)
        try files.removeItem(at:media(scoped).url(for:FolderMedia.digest(payload(99))))
        let diagnosticWork=work.standardizedFileURL
        let copy=diagnosticWork.appendingPathComponent("output/diagnostics/selected")
        _ = try StagingDiagnosticCopy.create(library:scoped,destination:copy,projectID:both.projects[0].id,workspace:diagnosticWork)
        let isolated=try JSONDecoder().decode(ConversationWorkspace.self,from:Data(contentsOf:json(copy)))
        try check(isolated.projects.count==1 && isolated.conversations.count==1 && isolated.conversations[0].draftAttachments==both.conversations[0].draftAttachments,"selected-Project diagnostic copy is self-contained and never reads another Project's missing media")
        // Actual app store shutdown/reopen through each backend, with fake providers:
        // loading and reconnecting must not deliver either room's unsent draft.
        for sqlite in [false,true] {
            let dir=root.appendingPathComponent("app-reopen-\(sqlite)");try files.createDirectory(at:dir,withIntermediateDirectories:true)
            var seed=original
            for i in seed.conversations.indices {seed.conversations[i].queuedText=nil;seed.conversations[i].queuedAttachments=nil}
            try JSONEncoder().encode(seed).write(to:json(dir))
            let environment=WorkspaceEnvironment(staging:true,library:dir)
            func open() -> ConversationStore { ConversationStore(directory:dir,transportFactory:{_,_ in DraftRecoveryTransport()},environment:environment,workspaceSandbox:environment,sqlite:sqlite) }
            var store:ConversationStore?=open()
            try check(store!.storageError==nil,"app store opens synthetic legacy drafts")
            let added=Attachment(name:"next.txt",mimeType:"text/plain",data:Data("retained next attachment".utf8))
            try store!.addAttachment(added,to:seed.conversations[1].id)
            store!.setDraft("next room draft",for:seed.conversations[1].id)
            store!.shutdown();let saved=await store!.saveDurably();try check(saved,"quit confirms the draft save");store=nil
            store=open();try check(store!.storageError==nil,"new app store reopens reference storage")
            await store!.start()
            let deadline=Date().addingTimeInterval(10)
            while store!.connecting,Date()<deadline {try await Task.sleep(for:.milliseconds(10))}
            let a=store!.savedConversation(seed.conversations[0].id)!,b=store!.savedConversation(seed.conversations[1].id)!
            try check(a.draft==seed.conversations[0].draft && a.draftAttachments==seed.conversations[0].draftAttachments,"quit/reopen keeps the first room's exact draft bytes")
            try check(b.draft=="next room draft" && b.draftAttachments==seed.conversations[1].draftAttachments+[added],"quit/reopen keeps the other room's edited draft and attachments")
            try check(DraftRecoveryTransport.sends==0,"reopening and reconnecting never deliver an unsent draft")
            store!.shutdown();_ = await store!.saveDurably();store=nil
            let backing = sqlite ? LibraryLayout.singleMedia(dir.appendingPathComponent("SQLite Library")) : media(dir)
            let priorJSON=try Data(contentsOf:json(dir))
            try files.removeItem(at:backing.url(for:FolderMedia.digest(added.data)))
            store=open()
            try check(store!.storageError != nil,"missing draft media blocks reopen, including SQLite with a valid older JSON backup")
            try check(try Data(contentsOf:json(dir))==priorJSON,"failed reopen does not replace the library or backup with an empty draft")
            store=nil
        }
        // Real SIGKILL before publication, during an uncommitted transaction, after
        // a reported durable save, and during repeated draft/attachment replacement.
        for sqlite in [false,true] {for phase in ["media","transaction","published","streaming"] {
            let dir=root.appendingPathComponent("crash-\(sqlite)-\(phase)");try files.createDirectory(at:dir,withIntermediateDirectories:true)
            try persist(original,dir,sqlite)
            let next=generation(original,1);try JSONEncoder().encode(next).write(to:dir.appendingPathComponent("next.json"))
            let child=Process();child.executableURL=URL(fileURLWithPath:CommandLine.arguments[0])
            var env=ProcessInfo.processInfo.environment;env["SILKWIRE_DRAFT_CRASH_ROOT"]=dir.path;env["SILKWIRE_DRAFT_CRASH_SQL"]=sqlite ? "1":"0";env["SILKWIRE_DRAFT_CRASH_PHASE"]=phase;child.environment=env
            try child.run()
            let deadline=Date().addingTimeInterval(30)
            while !files.fileExists(atPath:dir.appendingPathComponent("ready").path),child.isRunning,Date()<deadline {try await Task.sleep(for:.milliseconds(10))}
            let reached=files.fileExists(atPath:dir.appendingPathComponent("ready").path)
            kill(child.processIdentifier,SIGKILL);child.waitUntilExit()
            try check(reached && child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL,"real SIGKILL reached \(sqlite ? "SQLite":"JSON") \(phase) boundary")
            let recovered=try load(dir,sqlite)
            if phase=="streaming" {
                let ack=Int(try String(contentsOf:dir.appendingPathComponent("ack")))!
                let n=Int(recovered.conversations[0].draft.split(separator:" ").last!)!
                try check(n>=ack && same(recovered,generation(original,n)),"every acknowledged streaming draft survives as one complete snapshot")
            } else {try check(try same(recovered,phase=="published" ? next:original),"crash recovers the complete expected draft with all attachment bytes")}
        }}
        print("PASS DraftMediaRecoveryTests: JSON + SQLite crash boundaries, legacy conversion, corruption, deduplication and portable exports")
    }
}
