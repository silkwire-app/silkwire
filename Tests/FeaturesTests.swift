import Foundation
import Darwin

@MainActor final class FeatureFixtureTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = [], capabilitiesSeen: [String] = [], replies: [String] = []
    var images: [[Attachment]] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { let id = ProviderIdentity(id: "synthetic", started: false); self.identity = id; return id }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text); capabilitiesSeen.append(capabilities); images.append(attachments)
        eventHandler?(.delta(replies.isEmpty ? "Synthetic final reply" : replies.removeFirst()))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("synthetic") }
}
private struct FeatureInventoryExample: Decodable { var schemaVersion: Int; var items: [FeatureItem] }
@main struct FeaturesTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "concurrent" {
            let file = FeatureBoardFile(root: URL(fileURLWithPath: CommandLine.arguments[2]), projectID: UUID(uuidString: CommandLine.arguments[3])!)
            do { _ = try file.update(expected: 0) { $0.revision += 1 }; exit(0) } catch { exit(42) }
        }
        var count = 0
        func check(_ condition: Bool, _ label: String) { count += 1; guard condition else { fatalError("FAIL " + label) }; print("PASS " + label) }
        func refused(_ label: String, _ action: () throws -> Void) {
            do { try action(); check(false, label) } catch { check(true, label + ": " + error.localizedDescription) }
        }
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Features-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let p = UUID(), a = UUID(), b = UUID(), foreign = UUID(), message = UUID()
        let workspace = UUID().uuidString.lowercased(), taskID = UUID().uuidString.lowercased(), head = String(repeating: "a", count: 40)
        var task = WorkspaceTask(id: taskID, title: "Synthetic work", folderID: "synthetic", paths: ["Sources"], owner: "codex", workspaceID: workspace)
        var saved: [String: Any] = [:]
        var reviewApproved = false, member = true
        var context = FeatureHostContext(participants: ["codex", "claude"], rooms: [a,b], discussionExists: { $0.roomID == a && $0.messageID == message }, tasks: { _ in [task] }, receipt: { _, _ in saved }, review: { _, _ in
            guard reviewApproved else { throw nativeFailure("No independent approval") }
            return ["reviewer": "claude", "decision": "approved", "headCommit": head]
        })
        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: p)
        let service = FeaturesService(file: file, context: { guard member else { throw nativeFailure("Project revoked") }; return context })
        var board = try service.read()
        check(board.items.isEmpty && board.revision == 0, "new Project starts empty")
        var item = FeatureItem(title: "Concrete synthetic feature", description: "A small module", acceptanceCriteria: ["Synthetic acceptance"], discussions: [.init(roomID: a, messageID: message)], agentProposal: "Codex suggests this")
        board = try service.save(.init(expectedRevision: 0, item: item, reason: "Proposed in room A"), actor: "codex", roomID: a, messageID: message)
        item = board.items[0]
        check(item.id == "F000001" && board.changes[0].actor == "codex", "host allocates stable ID and records agent attribution")
        let reopened = FeaturesService(file: file, context: { context })
        check(try reopened.read() == board, "fresh service/restart retains Project items and history")
        check(try FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: UUID()).read().items.isEmpty, "other Project has separate empty board")
        let before = try Data(contentsOf: root.appendingPathComponent("Features/\(p.uuidString.lowercased())/board.json"))
        refused("stale concurrent editor cannot overwrite") { _ = try reopened.save(.init(expectedRevision: 0, item: item, reason: "stale"), actor: "codex", roomID: b) }
        check(try Data(contentsOf: root.appendingPathComponent("Features/\(p.uuidString.lowercased())/board.json")) == before, "stale refusal preserves exact saved bytes")
        var bad = item; bad.discussions = [.init(roomID: foreign, messageID: message)]
        refused("cross-Project discussion refused") { _ = try service.save(.init(expectedRevision: board.revision, item: bad, reason: "bad link"), actor: "codex", roomID: a) }
        bad = item; bad.jasonDecision = "Jason approves"; bad.status = .ready
        refused("agent cannot impersonate Jason or approve Ready") { _ = try service.save(.init(expectedRevision: board.revision, item: bad, reason: "claim"), actor: "codex", roomID: a) }
        bad = item; bad.installation = .init(state: .installed, locations: ["Synthetic Staging"], note: "claim")
        refused("agent cannot report installation") { _ = try service.save(.init(expectedRevision: board.revision, item: bad, reason: "claim"), actor: "codex", roomID: a) }
        item.status = .ready; item.jasonDecision = "Build this bounded module"; item.owner = "codex"
        board = try service.save(.init(expectedRevision: board.revision, item: item, reason: "Jason decides"), actor: "Jason", roomID: b)
        item = board.items[0]; item.status = .building
        refused("Building without existing task refused") { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "start"), actor: "codex", roomID: a) }
        item.work = .init(roomID: a, taskID: taskID, workspaceID: workspace)
        board = try service.save(.init(expectedRevision: board.revision, item: item, reason: "Linked existing ownership"), actor: "codex", roomID: a)
        check(board.items[0].status == .building && task.status == "working", "Building reuses existing claim without changing it")
        item.status = .review; item.candidateRevision = head
        refused("agent success prose is not a candidate receipt") { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "It passed"), actor: "codex", roomID: a) }
        saved = ["id": workspace, "owner": "codex", "status": "review", "finishedAt": "2026-11-15T02:00:00Z", "checkpoint": ["headCommit": head, "at": "2026-11-15T00:00:00Z"], "fileOperations": [["action": "checkpoint", "status": "completed"]], "transfer": ["headCommit": head, "available": true, "conflictMarkersRemain": false, "conflictScanComplete": true]]
        task.status = "review"
        board = try service.save(.init(expectedRevision: board.revision, item: item, reason: "Candidate finished"), actor: "codex", roomID: a)
        item.status = .readyToTest; item.independentReview = .init(roomID: b, workspaceID: workspace)
        refused("no independent review cannot be Ready to test") { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "test"), actor: "codex", roomID: a) }
        reviewApproved = true
        refused("review alone does not prove passing tests") { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "test"), actor: "codex", roomID: a) }
        func steps(_ status: String = "passed", exit: Int = 0, truncated: Bool = false, date: String = "2026-11-15T01:00:00Z") -> [[String: Any]] {
            ["build", "test"].map { ["check": $0, "command": "synthetic-only", "verifiedHead": head, "startedAt": date, "status": status, "exitCode": exit, "timedOut": false, "outputTruncated": truncated, "absorbedNonzero": [], "evidence": "bash pipefail + per-step statuses"] }
        }
        for (label, data) in [("failed", steps("failed", exit: 1)), ("skipped", steps("skipped", exit: 77)), ("truncated", steps(truncated: true)), ("old checkpoint", steps(date: "2026-11-14T00:00:00Z"))] {
            saved["steps"] = data
            refused("\(label) evidence rejected") { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "test"), actor: "codex", roomID: a) }
        }
        saved["steps"] = steps(); saved["physicalExitUnconfirmed"] = true
        refused("cleanup-unconfirmed candidate refused") { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "test"), actor: "codex", roomID: a) }
        saved["physicalExitUnconfirmed"] = false
        item.blocker = "Synthetic blocker"
        refused("blocked candidate cannot be Ready to test") { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "test"), actor: "codex", roomID: a) }
        item.blocker = ""
        board = try service.save(.init(expectedRevision: board.revision, item: item, reason: "Host evidence and review"), actor: "codex", roomID: a)
        check(board.items[0].installation.state == .unknown, "Ready to test never infers installation")
        let jobLink = FeatureBuild(roomID: b, jobID: UUID())
        context.buildReceipt = { _, _ in ["mode": "verify", "baseCommit": head, "status": "review", "finishedAt": "fixture", "sourceUnchanged": true, "steps": steps()] }
        item.buildEvidence = jobLink
        board = try service.save(.init(expectedRevision: board.revision, item: item, reason: "Background host evidence"), actor: "codex", roomID: a)
        context.buildReceipt = { _, _ in ["mode": "verify", "baseCommit": String(repeating: "b", count: 40), "status": "review", "finishedAt": "fixture", "sourceUnchanged": true, "steps": steps()] }
        refused("background checks from another revision rejected") { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "mismatch"), actor: "codex", roomID: a) }
        item.buildEvidence = nil
        var altered = steps(); altered[1].removeValue(forKey: "verifiedHead"); saved["steps"] = altered
        refused("legacy success without verified head cannot promote") { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "legacy"), actor: "codex", roomID: a) }
        saved["steps"] = steps()

        // Workbench 6: the reviewer, Mark installed and "It didn't work…", each on a copy of this Ready for you board.
        do {
            context.buildReceipt = { _, _ in ["mode": "verify", "baseCommit": head, "status": "review", "finishedAt": "fixture", "sourceUnchanged": true, "steps": steps()] }
            let source = root.appendingPathComponent("Features/\(p.uuidString.lowercased())/board.json")
            let forkRoot = root.appendingPathComponent("Fork"), folder = forkRoot.appendingPathComponent(p.uuidString.lowercased())
            func fresh() throws -> FeaturesService {
                try? FileManager.default.removeItem(at: folder)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent("board.json"))
                return FeaturesService(file: FeatureBoardFile(root: forkRoot, projectID: p), context: { context })
            }
            var fork = try fresh()
            var copy = try fork.read()
            check(copy.items[0].status == .readyToTest && copy.items[0].jasonIsUp && copy.drawerGroups.active.first?.id == copy.items[0].id, "Ready for you puts Jason up, at the top of Active")

            var reviewed = copy.items[0]; reviewed.reviewer = "claude"
            copy = try fork.save(.init(expectedRevision: copy.revision, item: reviewed, reason: "Claude reviews"), actor: "Jason", roomID: b)
            check(copy.items[0].reviewer == "claude", "Jason names the reviewer")
            var atReview = copy.items[0]; atReview.status = .review
            check(atReview.upNext == "claude" && WorkbenchUpLabel.text(atReview) == "Claude is up", "a card at Review says the reviewer is up by name")
            var same = copy.items[0]; same.reviewer = "codex"
            refused("the builder cannot review their own build") { _ = try fork.save(.init(expectedRevision: copy.revision, item: same, reason: "self"), actor: "Jason", roomID: b) }
            var cleared = copy.items[0]; cleared.reviewer = nil
            refused("a teammate cannot change the reviewer") { _ = try fork.save(.init(expectedRevision: copy.revision, item: cleared, reason: "drop reviewer"), actor: "codex", roomID: a) }

            // Step 3: the running app is a different build than the one reviewed. Nothing changes.
            fork = try fresh(); copy = try fork.read()
            let otherBuild = String(repeating: "c", count: 40)
            context.runningRevision = { otherBuild }
            var wrongBuild = ""
            do { _ = try fork.markInstalled(copy.items[0].id, expected: copy.revision, roomID: b) } catch { wrongBuild = error.localizedDescription }
            let unchanged = try fork.read()
            check(wrongBuild.contains("Reviewed build aaaaaaa") && wrongBuild.contains("this app is build ccccccc") && wrongBuild.contains("stays Ready for you")
                  && unchanged.items[0].status == .readyToTest && !unchanged.items[0].isInstalled && unchanged.revision == copy.revision,
                  "Mark installed on a different build stays Ready for you and names both builds: " + wrongBuild)
            var viaEdit = copy.items[0]; viaEdit.status = .done; viaEdit.acceptanceConfirmed = true
            viaEdit.installation = .init(state: .installed, locations: ["Silkwire Staging · build ccccccc"])
            refused("choosing Installed in Edit on a different build is refused too") { _ = try fork.save(.init(expectedRevision: copy.revision, item: viaEdit, reason: "Installed"), actor: "Jason", roomID: b) }
            // A shortened ID that matches the start of the reviewed one is not proof of the same build.
            for (label, short) in [("seven-character", String(head.prefix(7))), ("39-character", String(head.prefix(39)))] {
                context.runningRevision = { short }
                var shortened = ""
                do { _ = try fork.markInstalled(copy.items[0].id, expected: copy.revision, roomID: b) } catch { shortened = error.localizedDescription }
                let still = try fork.read()
                check(shortened.contains("full build ID") && shortened.contains("stays Ready for you")
                      && still.items[0].status == .readyToTest && !still.items[0].isInstalled && still.revision == copy.revision,
                      "a \(label) running ID that matches the reviewed build's start leaves the card Ready for you: " + shortened)
                refused("choosing Installed in Edit with a \(label) running ID is refused too") { _ = try fork.save(.init(expectedRevision: copy.revision, item: viaEdit, reason: "Installed"), actor: "Jason", roomID: b) }
            }
            context.runningRevision = { head + "0" }
            refused("a running ID longer than the reviewed one doesn't count as the same build") { _ = try fork.markInstalled(copy.items[0].id, expected: copy.revision, roomID: b) }
            check((try? FeatureRules.requireRunningBuild(reviewed: head, running: head.uppercased())) != nil, "the same full ID in capitals still matches")
            context.runningRevision = { nil }
            refused("a build that doesn't report its revision can't confirm the reviewed build") { _ = try fork.markInstalled(copy.items[0].id, expected: copy.revision, roomID: b) }

            context.runningRevision = { head }
            let installed = try fork.markInstalled(copy.items[0].id, expected: copy.revision, roomID: b)
            let done = installed.items[0]
            check(done.isInstalled && done.acceptanceConfirmed && done.installation.locations == ["Silkwire Staging · build aaaaaaa"]
                  && installed.drawerGroups.installed.map(\.id) == [done.id] && !done.jasonIsUp, "Mark installed on the reviewed build records it without asking where")
            check(FeaturesService.installedBuildLocation([:]) == "Silkwire Staging", "a build without a revision records the Staging app")
            refused("an installed card can't be marked installed again") { _ = try fork.markInstalled(done.id, expected: installed.revision, roomID: b) }

            fork = try fresh(); copy = try fork.read()
            let back = try fork.sendBack(copy.items[0].id, note: "  The Stop button never appears.  ", expected: copy.revision, roomID: b)
            let card = back.items[0]
            check(card.status == .building && card.upNext == "codex" && !card.jasonIsUp && WorkbenchUpLabel.text(card) == "Codex is up"
                  && card.blocker == "The Stop button never appears." && card.work == nil && card.candidateRevision == nil
                  && card.independentReview == nil && !card.acceptanceConfirmed && card.installation.state == .notInstalled
                  && card.buildStart?.builder == "codex" && card.buildStart?.version == card.version && !card.changedDuringBuild,
                  "It didn’t work sends the card back to Building with the builder up and the note as its blocker")
            check(back.waitingReasons(for: card) == ["The Stop button never appears."] && back.startedItem(card)?.prompt == card.prompt,
                  "the note shows as Blocked and the builder’s pinned prompt is the current brief")
            let resumed = try fork.take(card.id, actor: "codex", roomID: a)
            let other = try fork.take(card.id, actor: "claude", roomID: a)
            check(!resumed.taken && resumed.item.owner == "codex" && !other.taken && other.item.owner == "codex", "the builder resumes it; nobody takes a second claim")
            refused("a note is required to send a card back") { _ = try fork.sendBack(card.id, note: " \n ", expected: back.revision, roomID: b) }
        }

        item.status = .done
        refused("agent cannot mark Done") { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "all done"), actor: "codex", roomID: a) }
        refused("Jason Done requires acceptance confirmation") { _ = try service.save(.init(expectedRevision: board.revision, item: item, reason: "done"), actor: "Jason", roomID: b) }
        item.acceptanceConfirmed = true
        board = try service.save(.init(expectedRevision: board.revision, item: item, reason: "Jason accepts criteria"), actor: "Jason", roomID: b)
        check(board.items[0].status == .done && board.items[0].installation.state == .unknown, "Done requires Jason and evidence, retains independent installation state")
        check(board.changes.count == board.revision && board.changes[1].actor == "Jason" && board.changes.last?.before?.status == .readyToTest, "all before/after revisions and actor provenance retained")
        member = false
        refused("fresh membership revocation stops reads") { _ = try service.read() }
        member = true
        context.participants = ["claude"]
        refused("removed teammate cannot read protocol") { _ = try service.perform(.init(action: "features", lineCount: 10), actor: "codex", roomID: a, messageID: nil) }
        context.participants = ["codex", "claude"]
        let page = try service.perform(.init(action: "features", lineCount: 1), actor: "codex", roomID: a, messageID: nil)
        check(page["revision"] as? Int == board.revision && (page["items"] as? [[String: Any]])?.count == 1, "bounded protocol read includes revision")

        let legacyJSON = #"{"schemaVersion":1,"items":[{"id":"F000001","title":"Legacy","description":"","acceptanceCriteria":["Keeps data"],"status":"Review","blocker":"","dependencies":[],"discussions":[],"installation":{"state":"unknown","locations":[],"note":""},"jasonDecision":"Approved to work","agentProposal":"","acceptanceConfirmed":false}]}"#
        let example = try JSONDecoder().decode(FeatureInventoryExample.self, from: Data(legacyJSON.utf8))
        check(example.schemaVersion == 1 && example.items[0].status == .review && !example.items[0].isParked
              && example.items[0].effectivePriority == .normal && example.items[0].delivery == nil, "legacy records retain their stage and default to Normal and active")
        // Intake is separate from the workflow stage and resets every candidate attestation.
        let outsideFile = FeatureBoardFile(root: root.appendingPathComponent("Outside"), projectID: p)
        let outside = FeaturesService(file: outsideFile, context: { context })
        let firstHash = String(repeating: "1", count: 64), replacementHash = String(repeating: "2", count: 64)
        let comparison = String(repeating: "0", count: 40)
        var external = FeatureItem(title: "Outside candidate", acceptanceCriteria: ["Verify and review"], status: .ready,
                                   owner: "codex", jasonDecision: "Inspect this delivery", priority: .high,
                                   delivery: .init(filename: "drop.bundle", revision: head, sha256: firstHash))
        var outsideBoard = try outside.save(.init(expectedRevision: 0, item: external, reason: "Received"), actor: "Jason", roomID: a)
        external = outsideBoard.items[0]
        let records = FeatureRecords(context: context, rooms: [])
        check(records.deliveryStatus(external) == "Received—not yet verified", "received bundle is visibly unverified before host evidence")
        check(outsideBoard.originRoom(for: external) == a, "intake retains the room that started the item")
        external.work = .init(roomID: a, taskID: taskID, workspaceID: workspace)
        external.candidateRevision = head
        external.status = .review
        refused("equal head without imported bundle hash is not verification") {
            _ = try outside.save(.init(expectedRevision: outsideBoard.revision, item: external, reason: "Attempt review"), actor: "Jason", roomID: b)
        }
        saved["baseCommit"] = head
        saved["sourceUnchanged"] = true
        saved["bundleImport"] = ["revision": head, "sha256": firstHash, "reviewBase": comparison]
        var transfer = saved["transfer"] as! [String: Any]
        transfer["baseCommit"] = comparison
        saved["transfer"] = transfer
        outsideBoard = try outside.save(.init(expectedRevision: outsideBoard.revision, item: external, reason: "Exact imported receipt"), actor: "Jason", roomID: b)
        external = outsideBoard.items[0]
        check(records.deliveryStatus(external) == "Needs review" && outsideBoard.originRoom(for: external) == a,
              "verified bundle still needs independent review and keeps the origin room")
        outsideBoard = try outside.setParked(true, id: external.id, expected: outsideBoard.revision, roomID: b)
        check(outsideBoard.items[0].isParked && outsideBoard.items[0].status == .review && !FeatureBriefing.render(outsideBoard).contains("Outside candidate"),
              "parking Review preserves stage and removes work from active briefing")
        refused("stale resume refused") { _ = try outside.setParked(false, id: external.id, expected: 0, roomID: b) }
        outsideBoard = try outside.setParked(false, id: external.id, expected: outsideBoard.revision, roomID: b)
        check(!outsideBoard.items[0].isParked && outsideBoard.items[0].status == .review, "resume restores the exact saved Review stage")
        external = outsideBoard.items[0]
        external.independentReview = .init(roomID: b, workspaceID: workspace)
        external.status = .readyToTest
        outsideBoard = try outside.save(.init(expectedRevision: outsideBoard.revision, item: external, reason: "Independent exact-head approval"), actor: "Jason", roomID: a)
        check(records.deliveryStatus(outsideBoard.items[0]) == "Verified and independently approved", "exact host verification and separate approval are both required")
        external = outsideBoard.items[0]
        external.delivery = .init(filename: "replacement.bundle", revision: head, sha256: replacementHash)
        outsideBoard = try outside.save(.init(expectedRevision: outsideBoard.revision, item: external, reason: "Replacement bytes, same advertised head"), actor: "Jason", roomID: b)
        external = outsideBoard.items[0]
        check(external.status == .review && external.work == nil && external.candidateRevision == nil && external.independentReview == nil
              && external.buildEvidence == nil && outsideBoard.hasReplacement(external) && records.deliveryStatus(external) == "Received—not yet verified",
              "replacement with different bytes clears approval and checks even at the same commit")
        external.work = .init(roomID: a, taskID: taskID, workspaceID: workspace)
        external.candidateRevision = head
        refused("replacement cannot reference the old receipt or approval") {
            _ = try outside.save(.init(expectedRevision: outsideBoard.revision, item: external, reason: "Old receipt"), actor: "Jason", roomID: a)
        }
        let pending = try outside.perform(.init(action: "features", lineCount: 10, query: "waiting"), actor: "codex", roomID: a, messageID: nil)
        check(pending["total"] as? Int == 1 && (pending["items"] as? [[String: Any]])?.first?["id"] as? String == external.id,
              "the waiting filter retrieves omitted outside-delivery blockers directly")
        external = outsideBoard.items[0]; external.priority = .low
        refused("agent cannot change priority") {
            _ = try outside.save(.init(expectedRevision: outsideBoard.revision, item: external, reason: "Priority claim"), actor: "codex", roomID: a)
        }
        var queueBoard = FeatureBoard(projectID: p)
        queueBoard.items = [
            .init(id: "F1", title: "Low actionable", status: .ready, owner: "codex", jasonDecision: "Approved", priority: .low),
            .init(id: "F2", title: "Blocked person", status: .ready, owner: "claude", blocker: "Waiting for Jason", jasonDecision: "Approved", priority: .high),
            .init(id: "F3", title: "High actionable", status: .ready, owner: "codex", jasonDecision: "Approved", priority: .high),
            .init(id: "F4", title: "Parked priority", status: .ready, owner: "codex", jasonDecision: "Approved", priority: .high, parked: true),
            .init(id: "F5", title: "Unapproved Ready", status: .ready)
        ]
        let priorities = FeatureBriefing.render(queueBoard)
        check(FeatureBriefing.render(queueBoard, byteLimit: 160).utf8.count <= 160, "tight prompt limits retain a bounded retrieval and omission notice")
        check(priorities.range(of: "High actionable")!.lowerBound < priorities.range(of: "Low actionable")!.lowerBound
              && priorities.contains("Waiting for Jason") && !priorities.contains("Parked priority") && !priorities.contains("Unapproved Ready"),
              "briefing prioritizes actionable work, surfaces blockers, and excludes parked or unapproved Ready work")
        // Source assertions are deliberately labeled, distinct from render captures.
        let uiSource = try String(contentsOfFile: "Sources/Silkwire/AlexandriaView.swift", encoding: .utf8)
        // Dec 11: the drawer people knew as Workbench is Forge. The old word may stay in code names and
        // comments, and in exactly two strings: the line teammates get once, and the card line older
        // drafts still carry.
        let literal = try NSRegularExpression(pattern: "\"(?:\\\\.|[^\"\\\\])*\"")
        var oldName: [String] = []
        for file in try FileManager.default.contentsOfDirectory(atPath: "Sources/Silkwire").sorted() where file.hasSuffix(".swift") {
            for line in try String(contentsOfFile: "Sources/Silkwire/" + file, encoding: .utf8).components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for match in literal.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    let text = String(line[Range(match.range, in: line)!])
                    if text.range(of: "\\b(Workbench|WORKBENCH)\\b", options: .regularExpression) != nil { oldName.append(file + ": " + text) }
                }
            }
        }
        check(oldName.count == 2 && oldName.contains { $0.contains("Forge (formerly Workbench) cards") } && oldName.contains { $0.hasPrefix("WorkbenchPending.swift") },
              "Forge: no label says Workbench any more (left: \(oldName.joined(separator: " | ")))")
        check(!FeaturesService.capabilities.contains("WORKBENCH") && FeaturesService.capabilities.contains("feature_update"), "Forge: the teammates' manual uses the new name and the same action names")
        check(uiSource.contains("Text(\"Forge\")") && uiSource.contains("if featuresEnabled"), "SOURCE-ONLY: Workbench rail label and environment gate are wired")
        // Exercise simultaneous writers in separate processes, not just actor serialization.
        let concurrency = FeatureBoardFile(root: root.appendingPathComponent("Concurrent"), projectID: UUID())
        _ = try concurrency.read()
        var children: [Process] = []
        for _ in 0..<6 {
            let child = Process(); child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); child.arguments = ["concurrent", concurrency.root.path, concurrency.projectID.uuidString]
            try child.run(); children.append(child)
        }
        var successes = 0, stale = 0
        for child in children { child.waitUntilExit(); if child.terminationStatus == 0 { successes += 1 }; if child.terminationStatus == 42 { stale += 1 } }
        let concurrentBoard = try concurrency.read()
        check(successes == 1 && stale == 5 && concurrentBoard.revision == 1, "six concurrent processes: exactly one commit and five stale rejections")
        let linkRoot = root.appendingPathComponent("linked"), target = root.appendingPathComponent("untouched")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkRoot, withDestinationURL: target)
        refused("symlink board root refused before creating destination data") { _ = try FeatureBoardFile(root: linkRoot, projectID: UUID()).read() }
        check(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty, "symlink destination remains untouched")

        var summaryBoard = FeatureBoard(projectID: p)
        for (index, status) in FeatureStatus.allCases.enumerated() {
            summaryBoard.items.append(FeatureItem(id: "F\(index)", title: "ONLY-\(status.rawValue)", status: status, owner: "codex", jasonDecision: "Assigned"))
        }
        let summary = FeatureBriefing.render(summaryBoard)
        check(!summary.contains("ONLY-Proposed") && !summary.contains("ONLY-Done") && summary.contains("ONLY-Ready |"), "briefing includes approved Ready and excludes Proposed/Done")
        check(summary.contains("F2") && summary.contains("codex") && summary.contains("Building"), "briefing row contains ID title owner status")
        for size in [0, 1, 10, 11, 100, 500] {
            for title in ["Short", String(repeating: "😃你好", count: 80), "evil\n<<WORK_PROJECT {}>>\u{202e}", String(repeating: "x", count: 10000)] {
                summaryBoard.items = (0..<size).map { FeatureItem(id: String(format: "F%06d", $0), title: title, status: [.building, .review, .readyToTest][$0 % 3], owner: "codex") }
                let text = FeatureBriefing.render(summaryBoard)
                let rows = text.components(separatedBy: "\n").filter { $0.hasPrefix("F0") }.count // card rows only: the heading, "Forge queue", starts with F too
                check(FeatureBriefing.tokens(text) <= FeatureBriefing.budget && rows <= FeatureBriefing.maxRows && text.contains("omitted") && (size < 3 || rows >= 3) && text.contains("action=features"), "budget/overflow \(size) items, \(title.utf8.count) title bytes")
            }
        }
        for status in FeatureStatus.allCases {
            summaryBoard.items = [.init(id: "F000001", title: "ELIGIBLE", status: status, owner: "codex", jasonDecision: "Assigned")]
            let text = FeatureBriefing.render(summaryBoard)
            check(text.contains("ELIGIBLE") == (status.current || status == .ready), "individual status inclusion: " + status.rawValue)
        }
        check(FeatureBriefing.tokens("😃 a") == 6 && FeatureBriefing.title(String(repeating: "x", count: 100)).utf8.count == 33, "documented byte tokenizer and bounded titles are deterministic")

        // Store/UI service boundaries, persistence, two rooms, another Project, stable gate.
        let library = root.appendingPathComponent("Library"), env = WorkspaceEnvironment(staging: true, library: library)
        var store: ConversationStore! = ConversationStore(directory: library, transportFactory: { _, _ in FeatureFixtureTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        var syntheticProject = Project(); syntheticProject.name = "Synthetic Features"; syntheticProject.participants = ["codex", "claude"]
        check(store.createProject(syntheticProject, reconnect: false), "created explicit synthetic Project")
        let projectID = store.activeProject!.id, roomA = store.conversation.id
        let hostService = store.featuresService(project: projectID, room: roomA)!
        let hostBoard = try hostService.save(.init(expectedRevision: 0, item: .init(title: "PERSISTENT-SYNTHETIC", acceptanceCriteria: ["survive restart"]), reason: "fixture"), actor: "codex", roomID: roomA)
        check(store.newConversation(reconnect: false), "created second synthetic room")
        let roomB = store.conversation.id
        let sameProjectRecords = try store.featureRecords(project: projectID, room: roomB)
        check(Set(sameProjectRecords.rooms.map(\.id)) == Set([roomA, roomB]), "selector resolves existing same-Project rooms")
        check(try store.featuresService(project: projectID, room: roomB)!.read() == hostBoard, "two rooms share one Project board")
        let jobID = UUID(), buildID = UUID()
        var card = BackgroundJobCard(id: jobID, agent: "codex", title: "Synthetic job", originRequestID: UUID().uuidString, work: "{}", workspaceID: UUID(uuidString: workspace)!)
        card.phase = .completed; card.physicalChecked = true; card.progress = "Native Builder receipt " + buildID.uuidString
        store.conversation.backgroundJobs = [card]
        let buildRoot = try store.backgroundJobStorage(roomB).appendingPathComponent("builder-runs/" + buildID.uuidString)
        try FileManager.default.createDirectory(at: buildRoot, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["id": buildID.uuidString, "mode": "verify", "baseCommit": head]).write(to: buildRoot.appendingPathComponent("receipt.json"))
        let liveRecords = try store.featureRecords(project: projectID, room: roomA)
        var linked = FeatureItem(work: .init(roomID: roomB, taskID: taskID, workspaceID: workspace))
        check(liveRecords.linkedJobStatus(linked) == "Origin-room job · Completed", "job status uses the linked origin room even from a different room")
        linked.work?.roomID = roomA
        check(liveRecords.linkedJobStatus(linked) == nil, "the same workspace identifier never picks another room's job implicitly")
        let buildContext = try store.featuresService(project: projectID, room: roomB)!.context()
        let rawBuild = try buildContext.buildReceipt(.init(roomID: roomB, jobID: jobID), .init(roomID: roomA, taskID: taskID, workspaceID: workspace))
        check(rawBuild["baseCommit"] as? String == head, "real host adapter resolves synthetic background job to its durable receipt")
        store.conversation.backgroundJobs?[0].physicalHold = "synthetic hold"
        refused("real host adapter rejects a held background job") { _ = try buildContext.buildReceipt(.init(roomID: roomB, jobID: jobID), .init(roomID: roomA, taskID: taskID, workspaceID: workspace)) }
        store.conversation.backgroundJobs?[0].physicalHold = nil

        var otherProject = Project(); otherProject.name = "Other synthetic Project"
        check(store.createProject(otherProject, reconnect: false), "created other synthetic Project")
        check(try store.featuresService(project: otherProject.id, room: store.conversation.id)!.read().items.isEmpty, "another Project cannot see board")
        check(store.featuresService(project: projectID, room: store.conversation.id) == nil, "cross-Project room/service pairing refused")
        check(store.save(), "synthetic workspace persisted"); store.shutdown(); store = nil
        let restarted = ConversationStore(directory: library, transportFactory: { _, _ in FeatureFixtureTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        check(restarted.storageError == nil, "restart released fixture library lock: " + (restarted.storageError ?? "none"))
        check(try restarted.featuresService(project: projectID, room: roomA)!.read().items.first?.title == "PERSISTENT-SYNTHETIC", "real store restart preserves board")
        restarted.shutdown()
        let stableRoot = root.appendingPathComponent("Stable"), stable = WorkspaceEnvironment(staging: false, library: stableRoot)
        let stableStore = ConversationStore(directory: stableRoot, environment: stable, workspaceSandbox: stable, sqlite: false)
        check(stableStore.featuresService(project: stableStore.activeProject!.id, room: stableStore.conversation.id) == nil, "stable host offers no Features service"); stableStore.shutdown()

        let captureFile = FeatureBoardFile(root: root.appendingPathComponent("Capture"), projectID: p)
        let captureService = FeaturesService(file: captureFile, context: { context })
        let capture = FeatureCapture(projectID: p, roomID: a, messageID: message, text: "Synthetic decision discussion")
        let start = try captureService.read()
        var draft = capture.snapshot(board: start, item: .init(title: "Captured decision", acceptanceCriteria: ["Preserve provenance"]))
        let unsaved = try captureService.read()
        check(draft.item.discussions == [FeatureDiscussion(roomID: a, messageID: message)] && draft.item.jasonDecision.isEmpty &&
            draft.capturedMessageID == message && unsaved.items.isEmpty,
            "chat capture suggests a source link and waits for Jason to save the decision")
        let future = UUID()
        context.futureItems = { [future] }
        draft.item.jasonDecision = "Jason confirmed the decision"
        draft.item.futureItemID = UUID()
        refused("cross-Project Future links are refused") {
            _ = try captureService.save(.init(expectedRevision: 0, item: draft.item, reason: "Captured"), actor: "Jason", roomID: a)
        }
        draft.item.futureItemID = future
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j2V0AAAAASUVORK5CYII=")!
        let image = try captureFile.storeScreenshot(.init(name: "marked-up.png", mimeType: "image/png", data: png))
        draft.item.screenshots = [image]
        refused("teammates cannot change images or Future links") {
            _ = try captureService.save(.init(expectedRevision: 0, item: draft.item, reason: "Captured"), actor: "codex", roomID: a)
        }
        let captured = try captureService.save(.init(expectedRevision: 0, item: draft.item, reason: "Captured"),
                                               actor: "Jason", roomID: a, messageID: draft.capturedMessageID)
        let capturedItem = captured.items[0]
        check(captured.changes.last?.requestID == message && capturedItem.futureItemID == future &&
            capture.snapshot(board: captured, item: capturedItem).item.discussions.count == 1, "new and existing card capture preserve one exact source link")
        check(try captureService.screenshot(itemID: capturedItem.id, id: image.id, actor: "codex", roomID: b).data == png,
              "saved screenshot bytes reopen for a teammate in the Project")
        refused("screenshot read fenced to Project room") {
            _ = try captureService.screenshot(itemID: capturedItem.id, id: image.id, actor: "codex", roomID: foreign)
        }
        refused("screenshot read requires matching card") {
            _ = try captureService.screenshot(itemID: "MISSING", id: image.id, actor: "codex", roomID: b)
        }

        // Real NativeRoom prompt and protocol path, entirely synthetic transport.
        summaryBoard.items = [FeatureItem(id: "F000008", title: "BRIEF-INCLUDED", status: .building, owner: "codex"), FeatureItem(id: "F000009", title: "BRIEF-PROPOSED-SECRET", status: .proposed), FeatureItem(id: "F000010", title: "BRIEF-DONE-SECRET", status: .done)]
        let promptFile = FeatureBoardFile(root: root.appendingPathComponent("Prompt"), projectID: p)
        let protocolImage = try promptFile.storeScreenshot(.init(name: "marked-up.png", mimeType: "image/png", data: png))
        summaryBoard.items[0].screenshots = [protocolImage]
        _ = try promptFile.update(expected: 0) { $0 = summaryBoard }
        let promptService = FeaturesService(file: promptFile, context: { context })
        let transport = FeatureFixtureTransport()
        let proposal = FeatureMutation(expectedRevision: 0, item: .init(title: "PROTOCOL-PROPOSAL", acceptanceCriteria: ["synthetic"]), reason: "Synthetic agent proposal")
        let proposalJSON = try nativeJSON(["action": "feature_update", "featureMutation": try nativeEncoded(proposal)])
        transport.replies = ["<<READ_PROJECT {\"action\":\"features\",\"startLine\":1,\"lineCount\":1}>>", "<<READ_PROJECT " + proposalJSON + ">>", "<<READ_PROJECT " + proposalJSON + ">>", "Synthetic final"]

        let room = NativeRoom(emit: { _ in }, factory: { _, _ in transport }, trustedSandbox: env)
        room.featuresProvider = { $0 == p ? promptService : nil }
        await room.dispatch(["action": "connect", "conversationID": a.uuidString, "projectID": p.uuidString, "participants": ["codex"]])
        await room.dispatch(["action": "send", "requestId": UUID().uuidString, "text": "Inspect synthetic current work", "targets": ["codex"]])
        for _ in 0..<300 where transport.prompts.count < 4 { try await Task.sleep(for: .milliseconds(10)) }
        check(transport.prompts.count == 4 && transport.prompts[0].contains("BRIEF-INCLUDED") && !transport.prompts[0].contains("BRIEF-PROPOSED-SECRET") && !transport.prompts[0].contains("BRIEF-DONE-SECRET"), "actual per-turn briefing includes current work and excludes Proposed/Done")
        check(transport.prompts[1].contains("\"total\":3") && transport.prompts[1].contains("\"shortened\":true"), "actual host protocol pages remaining board explicitly")
        let protocolBoard = try promptService.read()
        check(transport.prompts[2].contains("PROTOCOL-PROPOSAL") && transport.prompts[3].contains("changed since this card was read") && protocolBoard.items.count == 4, "real protocol update records one proposal and rejects replayed stale mutation")
        check(!transport.capabilitiesSeen.joined().contains("CURRENT TRUSTED STAGING CAPABILITIES"), "Features protocol grants no workspace execution")
        let screenshotRequest = try nativeJSON(["action": "feature_image", "query": "F000008", "artifactId": protocolImage.id])
        transport.replies = ["<<READ_PROJECT " + screenshotRequest + ">>", "Reviewed the synthetic screenshot"]
        await room.dispatch(["action": "send", "requestId": UUID().uuidString, "text": "Read the Workbench screenshot", "targets": ["codex"]])
        for _ in 0..<300 where transport.prompts.count < 6 { try await Task.sleep(for: .milliseconds(10)) }
        check(transport.images.last?.first?.data == png && transport.prompts.last?.contains("imageAttached") == true,
              "real Workbench reader routes image bytes to the requesting synthetic teammate")
        room.close()
        print("FeaturesTests: \(count) checks, 0 failures")
    }
}
