import Foundation

/// Explicit Project outputs only. No transcript, task prompt, provider identity or folder grant is copied.
struct ProjectArtifactStore {
    // Live publication and archived-room backfill can overlap. Serialize the
    // read/compare/atomic replacement so a delayed snapshot cannot undo finish.
    private static let publication = NSLock()
    let root: URL
    init(storage: URL, projectID: UUID) { root = storage.appendingPathComponent("Project Artifacts/" + projectID.uuidString.lowercased()) }
    static func lifecycle(_ receipt: [String: Any]) -> String {
        guard receipt["finishedAt"] != nil else { return "still running" }
        if receipt["status"] as? String == "needs-review" {
            if let transfer = receipt["transfer"] as? [String: Any], transfer["available"] as? Bool == true,
               let head = transfer["headCommit"] as? String, let base = transfer["baseCommit"] as? String,
               !head.isEmpty, !base.isEmpty, head != base {
                return "change saved; cleanup pending"
            }
            return "cleanup pending"
        }
        return "finished"
    }

    private static func supported(_ receipt: [String: Any]) -> Bool {
        guard let status = receipt["status"] as? String, receipt["receiptSaveFailed"] as? Bool != true else { return false }
        if receipt["finishedAt"] == nil { return ["preparing", "active", "running", "building", "testing", "editing"].contains(status) }
        return receipt["finishedAt"] is String && ["review", "failed", "stopped", "needs-review"].contains(status)
    }

    // Rebuild latest-attempt counts even for older snapshots that retained a
    // previous pass while the same named check was being run again.
    private static func evidence(_ steps: [[String: Any]]) -> [[String: Any]] {
        let keys: Set<String> = ["command", "kind", "status", "exitCode", "outputTruncated", "timedOut", "check", "evidence", "startedAt", "finishedAt", "absorbedNonzero", "verifiedHead"]
        return steps.map { step in
            var value = step.filter { keys.contains($0.key) }
            if let absorbed = step["absorbedNonzero"] as? [[String: Any]] {
                value["absorbedNonzero"] = absorbed.map { $0.filter { ["exitCode", "command"].contains($0.key) } }
            }
            if step["status"] as? String == "passed",
               (step["exitCode"] as? NSNumber)?.intValue != 0 || !(step["finishedAt"] is String) || step["timedOut"] as? Bool == true ||
               (step["absorbedNonzero"] as? [[String: Any]])?.isEmpty == false {
                value["status"] = "unconfirmed"
            }
            return value
        }
    }

    func record(_ receipt: [String: Any], from workspace: URL) throws {
        guard let id = receipt["id"] as? String, let uuid = UUID(uuidString: id),
              let owner = receipt["owner"] as? String, roomAgents.contains(owner),
              Self.supported(receipt) else { return }
        Self.publication.lock()
        defer { Self.publication.unlock() }
        let finished = receipt["finishedAt"] != nil
        if let existing = saved(id) {
            if !finished {
                guard existing.receipt["finishedAt"] == nil else { return }
                let old = existing.receipt["steps"] as? [[String: Any]] ?? []
                let new = receipt["steps"] as? [[String: Any]] ?? []
                if old.count > new.count || (old.count == new.count && old.last?["finishedAt"] != nil && new.last?["finishedAt"] == nil) { return }
                if receipt["status"] as? String == "preparing" { return }
            } else if existing.receipt["finishedAt"] as? String == receipt["finishedAt"] as? String,
                      existing.receipt["status"] as? String == receipt["status"] as? String,
                      (existing.receipt["transfer"] as? [String: Any])?["bundleSha256"] as? String == (receipt["transfer"] as? [String: Any])?["bundleSha256"] as? String {
                return // Do not recopy immutable bundles when another room opens.
            }
        }
        let target = root.appendingPathComponent(uuid.uuidString)
        var keys: Set<String> = ["id", "owner", "status", "mode", "branch", "baseCommit", "startedAt"]
        if finished { keys.formUnion(["finishedAt", "diff", "diffTruncated", "sourceUnchanged", "applied", "executionStatus", "physicalExitUnconfirmed", "physicalExitConfirmed", "ownershipState"]) }
        var output = receipt.filter { keys.contains($0.key) }
        if let checkpoint = receipt["checkpoint"] as? [String: Any] {
            output["checkpoint"] = checkpoint.filter { ["headCommit", "at"].contains($0.key) }
        }
        if let applied = output["applied"] as? [[String: Any]] {
            let fields: Set<String> = ["fromWorkspace", "fromOwner", "sourceBase", "sourceHead", "workspaceBase", "workspaceHeadBefore", "workspaceHeadAfter", "mergeBase", "sameBase", "conflicts", "cleanly", "incomingFiles", "appliedAt"]
            output["applied"] = applied.map { $0.filter { fields.contains($0.key) } }
        }
        let steps = Self.evidence(receipt["steps"] as? [[String: Any]] ?? [])
        output["steps"] = steps
        output["checks"] = NativeBuilder.checkSummary(steps)
        output["lifecycle"] = Self.lifecycle(receipt)
        output["outputPolicy"] = "Raw command output and private summaries stay in the originating room; source diff, transfer and recorded check outcomes are shared."
        output["scope"] = "Project artifact; carries no room permissions or private transcript"
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if finished, let recorded = receipt["transfer"] as? [String: Any], recorded["available"] as? Bool == true {
            let transferKeys: Set<String> = ["available", "headCommit", "baseCommit", "branch", "bundleSha256", "patchSha256", "changedFiles", "conflictMarkersRemain", "conflictScanComplete"]
            var transfer = recorded.filter { transferKeys.contains($0.key) }
            let directory = target.appendingPathComponent("transfer")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for (name, hashKey, pathKey) in [("changes.bundle", "bundleSha256", "bundlePath"), ("changes.patch", "patchSha256", "patchPath")] {
                let source = workspace.appendingPathComponent("transfer/" + name)
                guard (try? source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                      let expected = transfer[hashKey] as? String,
                      let bytes = try? Data(contentsOf: source), StagingInstaller.sha(bytes) == expected else {
                    throw nativeFailure("Project artifact \(id): \(name) does not match its finished receipt. Nothing shared.")
                }
                let file = directory.appendingPathComponent(name)
                try bytes.write(to: file, options: .atomic); transfer[pathKey] = file.path
            }
            output["transfer"] = transfer
        }
        try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]).write(to: target.appendingPathComponent("receipt.json"), options: .atomic)
    }
    func saved(_ id: String) -> (agent: String, root: URL, receipt: [String: Any])? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        let directory = root.appendingPathComponent(uuid.uuidString)
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("receipt.json")),
              var value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (value["id"] as? String).flatMap(UUID.init(uuidString:)) == uuid,
              let owner = value["owner"] as? String, roomAgents.contains(owner), Self.supported(value) else { return nil }
        let steps = Self.evidence(value["steps"] as? [[String: Any]] ?? [])
        value["steps"] = steps
        value["checks"] = NativeBuilder.checkSummary(steps)
        return (owner, directory, value)
    }
    func catalogPage(start: Int, count: Int) throws -> [String: Any] {
        guard start > 0, (1...200).contains(count) else { throw nativeFailure("Use a positive artifact offset and 1–200 results.") }
        let files = ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let page: [[String: String]] = files.dropFirst(min(files.count, start - 1)).prefix(count).compactMap { file in
            guard let saved = saved(file.lastPathComponent) else { return nil }
            return ["id": file.lastPathComponent.lowercased(), "owner": saved.agent, "receiptStatus": saved.receipt["status"] as? String ?? "unknown", "kind": "Project artifact", "lifecycle": Self.lifecycle(saved.receipt)]
        }
        return ["artifacts": page, "total": files.count, "startLine": start, "scope": "current Project receipts only. Raw output and live worktree diffs stay in the originating room."]
    }
    @MainActor static func artifact(_ receipt: [String: Any]) -> NativeBuildArtifact {
        let id = (receipt["id"] as? String ?? "").lowercased()
        let state = receipt["status"] as? String == "needs-review" ? "unconfirmed" : ConversationStore.builderMessageState(receipt["status"] as? String)
        return NativeBuildArtifact(id: id, text: NativeWorkspaceReceipt.text(receipt), state: state)
    }
    @MainActor func artifacts() -> [NativeBuildArtifact] {
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let recent = files.compactMap { file -> (URL, Date)? in
            guard UUID(uuidString: file.lastPathComponent) != nil,
                  let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
            return (file, date)
        }.sorted { $0.1 < $1.1 }.suffix(8)
        return recent.compactMap { file, _ in
            guard let saved = saved(file.lastPathComponent) else { return nil }
            return Self.artifact(saved.receipt)
        }
    }
}
