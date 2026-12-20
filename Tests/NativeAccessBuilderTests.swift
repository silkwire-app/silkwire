import Foundation
import Darwin
@MainActor final class FixtureBuilderTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    private var step = 0
    let edits: Bool
    var sendsInFlight = 0
    var overlappingSends = false
    var failAcknowledgment = false
    private let ownership: HostExecutionCoordinator
    private let witnessRoot: URL
    private let suppliesWitness: Bool
    private var witness: HostLocalExecutionEvidence?
    private var closed = false
    private(set) var joinedWorkers = 0
    private(set) var witnessedCleanup = false
    private(set) var providerExitEvidence: String?
    private static let providerFence = "Provider or remote work has no complete physical-exit witness."
    init(edits: Bool = true, ownership: HostExecutionCoordinator, witnessRoot: URL, suppliesWitness: Bool = true) {
        self.edits = edits; self.ownership = ownership; self.witnessRoot = witnessRoot; self.suppliesWitness = suppliesWitness
    }
    private var workerDirectory: URL { witnessRoot.appendingPathComponent("worktree") }
    private var workerTemporary: URL { witnessRoot.appendingPathComponent("tmp") }
    private var workerRepository: URL { witnessRoot.appendingPathComponent("repository") }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        // The fixture really launches its response worker. Record the actual durable
        // Builder attempt before any worker can run, exactly as the local executor does.
        let records = try await ownership.storage.snapshot().filter(\.holdsResources)
        guard records.count == 1, records[0].owner.kind == .foregroundBuild else { throw nativeFailure("Fixture requires one exact foreground admission") }
        for directory in [witnessRoot, workerDirectory, workerTemporary, workerRepository] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        if suppliesWitness {
            let evidence = HostLocalExecutionEvidence(identity: .init(records[0]), directory: witnessRoot, executionRoot: workerDirectory)
            try evidence.bind(workspaceID: records[0].operationID, jobID: nil)
            evidence.enableLocalTracking(); witness = evidence
        }
        let result = ProviderIdentity(id:"fixture-builder",started:false,model:"fixture",runId:nil,requestId:nil,turnId:nil); self.identity = result; return result
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sendsInFlight += 1; if sendsInFlight > 1 { overlappingSends = true }; defer { sendsInFlight -= 1 }
        step += 1
        let reply: String
        if !edits { reply = "Done. Everything is built and tested." }
        else if step == 1 { reply = "<<BUILDER_READ {\"path\":\"greeting.swift\"}>>" }
        else if step == 2 {
            let marker = text.range(of:"\n")!; let object = try JSONSerialization.jsonObject(with:Data(text[marker.upperBound...].utf8)) as! [String:Any]
            let hash = (object["result"] as! [String:Any])["sha256"] as! String
            reply = "<<BUILDER_WRITE " + (try nativeJSON(["path":"greeting.swift","expectedSha256":hash,"content":"print(\"Hello, Jason!\")\n"])) + ">>"
        } else { reply = "Updated greeting. Tests have not run yet." }
        let profile = NativeBuilder.commandSandbox(worktree: workerDirectory, temporary: workerTemporary, repository: workerRepository)
        let worker = try await NativeProcess.run(executable: "/usr/bin/sandbox-exec", arguments: ["-p", profile, "/usr/bin/printf", "%s", reply],
            directory: workerDirectory, environment: NativeBuilder.commandEnvironment(temporary: workerTemporary),
            physicalEvidence: witness, sandboxedPrivate: true)
        guard worker.exitCode == 0, !worker.truncated, worker.stdout == reply else { throw nativeFailure("Fixture response worker failed or changed its response") }
        joinedWorkers += 1
        eventHandler?(.replace(worker.stdout)); eventHandler?(.finished(status:"completed",message:nil))
        try await Task.sleep(nanoseconds:30_000_000)
        if failAcknowledgment { throw nativeFailure("Fixture late acknowledgment failure.") }
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }

    /// Test-only composition of two REAL local witnesses. The default Builder
    /// verifier quite correctly refuses arbitrary providers. This fixture is a
    /// closed local printf worker, so its complete coverage can be checked here.
    /// Never clear/rewrite the product's invalidation or manufacture a positive verdict.
    func verifyPhysicalExit(_ request: HostExitRequest) async -> HostPhysicalExit {
        let productAnswer = await request.evidence.verify(request)
        guard let witness, closed, sendsInFlight == 0, joinedWorkers == step, joinedWorkers > 0,
              witness.identity == request.identity, request.jobID == nil, !request.inherited else {
            return .unconfirmed(reason: "Fixture has no complete joined response-worker witness.")
        }
        let providerRequest = HostExitRequest(workspaceID: request.workspaceID, jobID: request.jobID, evidence: witness)
        guard case .privateCleanup(let providerProof) = await witness.verify(providerRequest),
              providerProof.identity == request.identity, providerProof.workspaceID == request.workspaceID, providerProof.jobID == request.jobID else {
            return .unconfirmed(reason: "Fixture response-worker kernel cleanup did not verify this exact attempt.")
        }
        providerExitEvidence = providerProof.evidence
        // Only the known provider coverage gap is covered by this independent
        // witness. All other product invalidations remain a hard refusal.
        guard case .unconfirmed(let reason) = productAnswer, reason == Self.providerFence else { return productAnswer }
        do {
            let registry = await ownership.storage.directory
            guard let manifest = try HostPrivateCleanupStore(directory: registry).load(request.identity),
                  manifest.sealed, manifest.disabledReason == Self.providerFence,
                  manifest.workspaceID == request.workspaceID, manifest.jobID == request.jobID,
                  let roots = manifest.roots, !roots.isEmpty, roots.count == manifest.tracked.count else {
                return .unconfirmed(reason: "Fixture cannot establish complete sealed Builder command coverage.")
            }
            // The unchanged native scanner checks the real Builder command tree.
            // No injected inspector, forged tokens, cleared flags or empty-scan stub.
            let commandAnswer = await Task.detached { await HostPrivateExecutionCleanup().sweep(manifest) }.value
            if case .privateCleanup = commandAnswer { witnessedCleanup = true }
            return commandAnswer
        } catch { return .unconfirmed(reason: "Fixture command witness unavailable: " + error.localizedDescription) }
    }
}
@main struct NativeAccessBuilderTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var passed = 0
        func check(_ value: Bool, _ name: String) throws { guard value else { throw nativeFailure("FAIL: " + name) }; passed += 1; print("PASS " + name) }
        func rejects(_ name: String, _ action: () throws -> Void) throws { do { try action() } catch { passed += 1; print("PASS " + name); return }; throw nativeFailure("FAIL accepted " + name) }
        let fixture = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-native-access-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:fixture,withIntermediateDirectories:true)
        let root = fixture.appendingPathComponent("source"); try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try Data("one\ntwo\nthree\n".utf8).write(to:root.appendingPathComponent("notes.md"))
        try Data([0,1,2]).write(to:root.appendingPathComponent("data.bin"))
        try Data("private".utf8).write(to:root.appendingPathComponent("credentials.txt"))
        try Data([1,2,3]).write(to:root.appendingPathComponent("image.png"))
        try FileManager.default.createSymbolicLink(at:root.appendingPathComponent("escape"),withDestinationURL:fixture)
        print("FIXTURE \(fixture.path) root \(root.path)")
        let access = NativeProjectAccess(); let grant = NativeProjectFolderGrant(id:"app",name:"App Source",root:root); access.update(grants:[grant])
        let listing = try access.perform(NativeProjectReadRequest(action:"list",folderID:"app"))
        try check((listing["excludedCount"] as? Int) == 4,"excluded image/binary/protected/link counts")
        for index in 1...3 {
            if index == 2 { access.update(grants:[grant]) }
            let repeated = try access.perform(.init(action:"list",folderID:"app",path:""))
            try check((repeated["entries"] as? [[String:String]]) == (listing["entries"] as? [[String:String]]) && repeated["excludedCount"] as? Int == 4,"root listing remains complete after earlier scan and grant refresh \(index)")
        }
        let read = try access.perform(NativeProjectReadRequest(action:"read",folderID:nil,path:"notes.md",startLine:2,lineCount:1))
        try check((read["lines"] as? [String]) == ["2: two"],"UTF-8 line ranges")
        try check(read["folderName"] as? String == "App Source","folder-qualified reference")
        let pastEnd = try access.perform(.init(action:"read",folderID:"app",path:"notes.md",startLine:Int.max,lineCount:200))
        try check((pastEnd["lines"] as? [String])?.isEmpty == true,"extreme line offset is empty rather than overflowing")
        try check(read["sha256"] as? String == NativeScopedRoot.sha256(Data("one\ntwo\nthree\n".utf8)),"ordinary file read includes exact content revision")
        let repeatedTree = try access.perform(.init(action:"tree",folderID:"app",depth:1))
        let rootSearch = try access.perform(.init(action:"search",folderID:"app",query:"two"))
        try check((repeatedTree["entries"] as? [[String:Any]])?.contains { $0["path"] as? String == "notes.md" } == true && (rootSearch["matches"] as? [[String:Any]])?.contains { $0["path"] as? String == "notes.md" } == true,"tree and search remain usable after repeated root scans")
        try rejects("traversal rejected") { _ = try access.perform(.init(action:"read",folderID:"app",path:"../outside")) }
        try rejects("symlink rejected") { _ = try access.perform(.init(action:"read",folderID:"app",path:"escape/outside")) }
        try rejects("credentials rejected") { _ = try access.perform(.init(action:"read",folderID:"app",path:"credentials.txt")) }
        try rejects("binary rejected") { _ = try access.perform(.init(action:"read",folderID:"app",path:"data.bin")) }
        let uuid = UUID().uuidString
        access.update(grants:[NativeProjectFolderGrant(id:uuid,name:"UUID folder",root:root)])
        let uuidRead = try access.perform(.init(action:"read",folderID:uuid.lowercased(),path:"notes.md"))
        try check(uuidRead["folderId"] as? String == uuid.lowercased(),"UUID folder identity is case canonical without broadening grants")
        access.update(grants:[])
        try rejects("disconnect revokes actual operation") { _ = try access.perform(.init(action:"read",folderID:"app",path:"notes.md")) }
        access.update(grants:[grant]); let moved = fixture.appendingPathComponent("moved")
        try FileManager.default.moveItem(at:root,to:moved); try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try rejects("root inode replacement rejected") { _ = try access.perform(.init(action:"list",folderID:"app")) }
        let scoped = try NativeScopedRoot(moved); let bytes = try scoped.readData("notes.md",singleLink:true); let hash = NativeScopedRoot.sha256(bytes)
        try scoped.write("notes.md",data:Data("changed\n".utf8),expected:hash)
        try check(try String(contentsOf:moved.appendingPathComponent("notes.md"),encoding:.utf8) == "changed\n","hash-checked replacement")
        try rejects("stale hash rejected") { try scoped.write("notes.md",data:bytes,expected:hash) }
        try scoped.write("new.swift",data:Data("// new\n".utf8),expected:nil)
        try rejects("new-file overwrite rejected") { try scoped.write("new.swift",data:bytes,expected:nil) }
        try FileManager.default.linkItem(at:moved.appendingPathComponent("new.swift"),to:moved.appendingPathComponent("hard.swift"))
        try rejects("hard-linked Builder read rejected") { _ = try scoped.readData("hard.swift",singleLink:true) }
        try rejects("hard-linked Builder write rejected") { try scoped.write("hard.swift",data:bytes,expected:NativeScopedRoot.sha256(Data("// new\n".utf8))) }
        try rejects("malformed broker request rejected") { _ = try NativeBuilder.parseRequest("Maybe <<BUILDER_READ {}>>") }
        let source = fixture.appendingPathComponent("builder-source"); try FileManager.default.createDirectory(at:source,withIntermediateDirectories:true)
        try Data("print(\"Hello\")\n".utf8).write(to:source.appendingPathComponent("greeting.swift"))
        let environment = ["PATH":"/usr/bin:/bin:/opt/homebrew/bin","HOME":NSHomeDirectory(),"GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1"]
        for args in [["init"],["add","greeting.swift"],["-c","user.name=Fixture","-c","user.email=fixture@example.com","commit","-m","Fixture"]] {
            let result = try await NativeProcess.run(executable:"/usr/bin/git",arguments:args,directory:source,environment:environment)
            guard result.exitCode == 0 else { throw nativeFailure("Git fixture failed") }
        }
        var receipts: [[String:Any]] = []
        let ownership = HostOwnershipDefault.coordinator
        let delayed = FixtureBuilderTransport(ownership: ownership, witnessRoot: fixture.appendingPathComponent("response-witness"))
        let builder = NativeBuilder(onReceipt:{ receipts.append($0) },storageRoot:fixture.appendingPathComponent("runs"),makeTransport:{ delayed }, ownership: ownership,
            verifyPhysicalExit: { await delayed.verifyPhysicalExit($0) })
        await builder.start(source:source,task:"Change greeting to Hello, Jason!",build:"/usr/bin/true",test:"/usr/bin/grep -q 'Hello, Jason!' greeting.swift",edit:true)
        try check(!delayed.overlappingSends,"terminal event waits for send acknowledgment before continuation")
        let final = receipts.last ?? [:]
        print("WITNESSED RECEIPT: " + (try nativeJSON(final)))
        print("WITNESSED PROVIDER EXIT: " + (delayed.providerExitEvidence ?? "missing"))
        try check(final["status"] as? String == "review","isolated edit reaches review")
        try check(delayed.joinedWorkers == 3 && delayed.witnessedCleanup && final["physicalExitUnconfirmed"] as? Bool != true,
                  "real response-worker and Builder command cleanup witnesses permit review")
        try check(try await ownership.storage.snapshot().filter(\.holdsResources).isEmpty, "witnessed fixture releases its exact ownership admission")
        guard let request = builder.physicalExitRequest else { throw nativeFailure("Missing exact physical-exit request") }
        let wrongRun = HostExitRequest(workspaceID: UUID(), jobID: request.jobID, evidence: request.evidence)
        try check(!(await delayed.verifyPhysicalExit(wrongRun)).permitsRelease, "fixture witness cannot release a different Builder run")
        try check(final["editingVerified"] as? Bool == true,"completed write plus diff evidence")
        try check(final["sourceUnchanged"] as? Bool == true,"source Git state unchanged")
        try check((final["steps"] as? [[String:Any]])?.count == 2
                  && (final["steps"] as? [[String:Any]])?.allSatisfy({ $0["status"] as? String == "passed" }) == true,"exact command results")
        try check((final["diff"] as? String)?.contains("Hello, Jason!") == true,"actual diff evidence")
        try check(try String(contentsOf:source.appendingPathComponent("greeting.swift"),encoding:.utf8) == "print(\"Hello\")\n","original bytes preserved")
        if let path = final["worktreePath"] as? String { try check(FileManager.default.fileExists(atPath:URL(fileURLWithPath:path).deletingLastPathComponent().appendingPathComponent("receipt.json").path),"durable final receipt") }
        let failedAck = FixtureBuilderTransport(ownership: ownership, witnessRoot: fixture.appendingPathComponent("ack-witness")); failedAck.failAcknowledgment = true
        let rejectedAck = NativeBuilder(onReceipt:{ receipts.append($0) },storageRoot:fixture.appendingPathComponent("ack-runs"),makeTransport:{ failedAck }, ownership: ownership,
            verifyPhysicalExit: { await failedAck.verifyPhysicalExit($0) })
        await rejectedAck.start(source:source,task:"Reject late failed acknowledgment",build:"/usr/bin/true",test:"",edit:true)
        try check(receipts.last?["status"] as? String == "failed" && (receipts.last?["fileOperations"] as? [[String:Any]])?.isEmpty == true,"late failed acknowledgment cannot execute broker operation")
        try check(failedAck.joinedWorkers == 1 && failedAck.witnessedCleanup,
                  "late acknowledgment scenario really ran its witnessed worker and released its admission")
        let summary = FixtureBuilderTransport(edits: false, ownership: ownership, witnessRoot: fixture.appendingPathComponent("summary-witness"))
        let noEdit = NativeBuilder(onReceipt:{ receipts.append($0) },storageRoot:fixture.appendingPathComponent("summary-runs"),makeTransport:{ summary }, ownership: ownership,
            verifyPhysicalExit: { await summary.verifyPhysicalExit($0) })
        await noEdit.start(source:source,task:"Change greeting",build:"/usr/bin/true",test:"",edit:true)
        try check(receipts.last?["status"] as? String == "failed" && receipts.last?["editingVerified"] as? Bool == false,"agent summary is not edit evidence")
        try check(summary.joinedWorkers == 1 && summary.witnessedCleanup,
                  "summary-only scenario really ran its witnessed worker and released its admission")
        let verifier = NativeBuilder(onReceipt:{ receipts.append($0) },storageRoot:fixture.appendingPathComponent("boundary-runs"), ownership: HostOwnershipDefault.coordinator)
        await verifier.start(source:source,task:"Verify source boundary",build:"/usr/bin/touch '"+source.appendingPathComponent("escaped.txt").path+"'",test:"",edit:false)
        try check(receipts.last?["status"] as? String == "failed" && !FileManager.default.fileExists(atPath:source.appendingPathComponent("escaped.txt").path),"command sandbox denies original-source writes")
        // The probe file must be inside HOME for the denial to apply; a checkout
        // outside HOME (for example under /private/tmp) cannot exercise this rule.
        if FileManager.default.currentDirectoryPath.hasPrefix(NSHomeDirectory() + "/") {
            let readBoundary = NativeBuilder(onReceipt:{ receipts.append($0) },storageRoot:fixture.appendingPathComponent("read-boundary-runs"), ownership: HostOwnershipDefault.coordinator)
            await readBoundary.start(source:source,task:"Verify private home reads denied",build:"/bin/cat '"+FileManager.default.currentDirectoryPath+"/Package.swift'",test:"",edit:false)
            try check(receipts.last?["status"] as? String == "failed","command sandbox denies unrelated home reads")
        } else { print("SKIP command sandbox denies unrelated home reads (checkout is outside HOME; run from a checkout under HOME)") }
        let metadataBoundary = NativeBuilder(onReceipt:{ receipts.append($0) },storageRoot:fixture.appendingPathComponent("git-boundary-runs"), ownership: HostOwnershipDefault.coordinator)
        await metadataBoundary.start(source:source,task:"Verify Git metadata protected",build:"/usr/bin/git update-ref refs/heads/not-approved HEAD",test:"",edit:false)
        try check(receipts.last?["status"] as? String == "failed","command sandbox denies private Git metadata writes")
        let insideStorage = NativeBuilder(onReceipt:{ receipts.append($0) },storageRoot:source.appendingPathComponent("not-allowed"), ownership: HostOwnershipDefault.coordinator)
        await insideStorage.start(source:source,task:"Reject overlapping storage",build:"/usr/bin/true",test:"",edit:false)
        try check(receipts.last?["status"] as? String == "failed" && !FileManager.default.fileExists(atPath:source.appendingPathComponent("not-allowed").path),"overlapping storage rejected before touching source")
        let stopBuilder = NativeBuilder(onReceipt:{ receipts.append($0) },storageRoot:fixture.appendingPathComponent("stop-runs"), ownership: HostOwnershipDefault.coordinator)
        let job = Task { @MainActor in await stopBuilder.start(source:source,task:"Stop fixture",build:"/bin/sleep 60 & child=$!; printf '%s' \"$child\" > child.pid; wait",test:"/usr/bin/false",edit:false) }
        var childPID: Int32?
        for _ in 0..<200 {
            if let path = receipts.last?["worktreePath"] as? String, let text = try? String(contentsOfFile:URL(fileURLWithPath:path).appendingPathComponent("child.pid").path,encoding:.utf8), let pid = Int32(text) { childPID = pid; break }
            try await Task.sleep(nanoseconds:20_000_000)
        }
        try check(childPID != nil,"stop fixture spawned owned descendant")
        stopBuilder.stop(); await job.value
        try check(receipts.last?["status"] as? String == "stopped","Stop preserves terminal stopped receipt")
        try check((receipts.last?["steps"] as? [[String:Any]])?.count == 1,"Stop does not run later test command")
        if let childPID { try check(kill(childPID,0) != 0 && errno == ESRCH,"Stop terminates owned descendant process group") }
        // Identical successful edit and actual response workers, but no kernel
        // response-worker witness and NO custom exit verifier: the production fence wins.
        let unwitnessedOwnership = HostExecutionCoordinator(directory: fixture.appendingPathComponent("unwitnessed-registry"))
        let unwitnessed = FixtureBuilderTransport(ownership: unwitnessedOwnership, witnessRoot: fixture.appendingPathComponent("unwitnessed-response"), suppliesWitness: false)
        let fencedBuilder = NativeBuilder(onReceipt: { receipts.append($0) }, storageRoot: fixture.appendingPathComponent("unwitnessed-runs"),
            makeTransport: { unwitnessed }, ownership: unwitnessedOwnership)
        await fencedBuilder.start(source: source, task: "An edit without a provider witness stays fenced", build: "/usr/bin/true", test: "/usr/bin/grep -q 'Hello, Jason!' greeting.swift", edit: true)
        let fenced = receipts.last ?? [:]
        print("UNWITNESSED RECEIPT: " + (try nativeJSON(fenced)))
        try check(unwitnessed.joinedWorkers == 3 && fenced["executionStatus"] as? String == "review" && fenced["editingVerified"] as? Bool == true && fenced["sourceUnchanged"] as? Bool == true
                  && (fenced["steps"] as? [[String: Any]])?.count == 2
                  && (fenced["steps"] as? [[String: Any]])?.allSatisfy { $0["status"] as? String == "passed" } == true,
                  "unwitnessed fixture genuinely completes its edit and both checks")
        try check(fenced["status"] as? String == "needs-review" && fenced["physicalExitUnconfirmed"] as? Bool == true
                  && fenced["physicalExitReason"] as? String == "Provider or remote work has no complete physical-exit witness.",
                  "fixture without a physical-exit witness stays needs-review")
        let held = try await unwitnessedOwnership.storage.snapshot().filter(\.holdsResources)
        try check(held.count == 1 && held[0].operationID == (fenced["id"] as? String).flatMap(UUID.init(uuidString:)),
                  "missing witness retains the exact durable ownership admission")
        print("\(passed) Native access/Builder checks passed. Fixture: \(fixture.path)")
    }
}
