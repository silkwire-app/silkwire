import Foundation

struct FeatureChoice<Value: Hashable>: Identifiable {
    var id: Value
    var label: String
}

@MainActor struct FeatureRecords {
    let context: FeatureHostContext
    let rooms: [Conversation]

    func roomName(_ id: UUID) -> String {
        guard let room = rooms.first(where: { $0.id == id }) else { return "Room unavailable" }
        return room.title + (room.archived ? " (archived)" : "")
    }

    func tasks(in id: UUID, owner: String?) throws -> [FeatureChoice<FeatureWork>] {
        guard rooms.contains(where: { $0.id == id }), context.rooms.contains(id) else { return [] }
        return try context.tasks(id).sorted { $0.updatedAt > $1.updatedAt }.compactMap { task in
            guard let workspace = task.workspaceID, owner == nil || task.owner == owner,
                  UUID(uuidString: task.id) != nil, UUID(uuidString: workspace) != nil else { return nil }
            let teammate = names[task.owner] ?? task.owner
            return FeatureChoice(id: .init(roomID: id, taskID: task.id, workspaceID: workspace),
                                 label: limitedUTF16(task.title, to: 96) + " · " + teammate + " · " + taskStatus(task))
        }
    }

    func revision(for item: FeatureItem) -> FeatureChoice<String>? {
        guard let work = item.work, let saved = context.receipt(work.roomID, work.workspaceID),
              let head = (saved["transfer"] as? [String: Any])?["headCommit"] as? String else { return nil }
        var exact = item
        exact.candidateRevision = head
        guard (try? FeatureRules.candidate(exact, context: context)) != nil else { return nil }
        return .init(id: head, label: "Finished workspace transfer · " + String(head.prefix(12)))
    }

    func approvals(for item: FeatureItem) -> [FeatureChoice<FeatureReview>] {
        guard let work = item.work, let saved = try? FeatureRules.candidate(item, context: context) else { return [] }
        return rooms.compactMap { room in
            let link = FeatureReview(roomID: room.id, workspaceID: work.workspaceID)
            var exact = item
            exact.independentReview = link
            guard let record = try? FeatureRules.approval(exact, receipt: saved, context: context),
                  let reviewer = record["reviewer"] as? String else { return nil }
            return .init(id: link, label: (names[reviewer] ?? reviewer) + " approved · " + roomName(room.id))
        }
    }

    func builds(for item: FeatureItem) -> [FeatureChoice<FeatureBuild>] {
        guard let work = item.work, let saved = try? FeatureRules.candidate(item, context: context) else { return [] }
        return rooms.flatMap { room in
            (room.backgroundJobs ?? []).compactMap { card -> FeatureChoice<FeatureBuild>? in
                guard card.workspaceID.uuidString.lowercased() == work.workspaceID.lowercased() else { return nil }
                let link = FeatureBuild(roomID: room.id, jobID: card.id)
                var exact = item
                exact.buildEvidence = link
                guard (try? FeatureRules.verifyChecks(exact, receipt: saved, context: context)) != nil else { return nil }
                return .init(id: link, label: limitedUTF16(card.title, to: 96) + " · " + roomName(room.id))
            }
        }
    }

    func deliveryStatus(_ item: FeatureItem) -> String? {
        guard item.delivery != nil else { return nil }
        guard let saved = try? FeatureRules.candidate(item, context: context) else { return "Received—not yet verified" }
        if (try? FeatureRules.approval(item, receipt: saved, context: context)) == nil { return "Needs review" }
        if (try? FeatureRules.verifyChecks(item, receipt: saved, context: context)) == nil { return "Approved revision · build or test evidence pending" }
        return "Verified and independently approved"
    }

    func linkedJobStatus(_ item: FeatureItem) -> String? {
        guard let work = item.work, let room = rooms.first(where: { $0.id == work.roomID }),
              let card = room.backgroundJobs?.filter({
                  $0.workspaceID.uuidString.lowercased() == work.workspaceID.lowercased()
              }).max(by: { $0.submittedAt < $1.submittedAt }) else { return nil }
        let suffix = card.physicalHold == nil ? "" : " · physical ownership held"
        return "Origin-room job · " + card.stateLabel + suffix
    }

    func summary(_ item: FeatureItem) -> [String] {
        var result: [String] = []
        if let delivery = item.delivery {
            result.append((deliveryStatus(item) ?? "Received—not yet verified") + " · " + delivery.filename)
            result.append("Advertised revision " + String(delivery.revision.prefix(12)))
        }
        if let work = item.work {
            if let task = try? context.tasks(work.roomID).first(where: { $0.id.lowercased() == work.taskID.lowercased() }) {
                result.append("Task “" + task.title + "” · " + taskStatus(task) + " · " + roomName(work.roomID))
            } else { result.append("Linked task is unavailable.") }
        }
        if let jobStatus = linkedJobStatus(item) { result.append(jobStatus) }
        guard let receipt = try? FeatureRules.candidate(item, context: context), let head = item.candidateRevision else {
            result.append("No finished host receipt verified for the selected revision.")
            return result
        }
        result.append("Finished workspace receipt matches revision " + String(head.prefix(12)) + ".")
        if let base = (receipt["bundleImport"] as? [String: String])?["reviewBase"] {
            result.append("Outside review comparison starts at " + String(base.prefix(12)) + ".")
        }
        do {
            let approval = try FeatureRules.approval(item, receipt: receipt, context: context)
            let reviewer = approval["reviewer"] as? String ?? "Independent teammate"
            result.append((names[reviewer] ?? reviewer) + " approved this exact revision and diff.")
        } catch { result.append("No independent approval is recorded for this revision.") }
        do {
            try FeatureRules.verifyChecks(item, receipt: receipt, context: context)
            result.append("Recorded build and test passed for this exact revision.")
        } catch { result.append("Passing build and test evidence is incomplete for this revision.") }
        return result
    }

    private func taskStatus(_ task: WorkspaceTask) -> String {
        switch task.status {
        case "working", "active": return "In progress"
        case "review": return "Awaiting review"
        case "done": return "Completed"
        case "stopped": return "Stopped"
        case "failed": return "Failed"
        case "handoff": return "Awaiting handoff"
        case "released": return "Released"
        default: return "Host status: " + limitedUTF16(task.status, to: 36)
        }
    }
}

extension ConversationStore {
    @MainActor func featureRecords(project: UUID, room: UUID) throws -> FeatureRecords {
        guard let service = featuresService(project: project, room: room) else { throw nativeFailure("Forge is unavailable for this Project.") }
        let context = try service.context()
        let rooms = context.rooms.compactMap { savedConversation($0) }.filter { $0.projectID == project }
        return FeatureRecords(context: context, rooms: rooms)
    }
}
