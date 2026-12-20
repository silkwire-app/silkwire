import Foundation
import Darwin

extension ConversationStore {
    @MainActor func featureFutureItems(project: UUID) -> [FutureItem] {
        let pages = savedProject(project)?.library?.filter {
            $0.title == FutureStore.pageTitle && $0.section == LibrarySection.shared.rawValue
        } ?? []
        guard pages.count == 1, let page = pages.first else { return [] }
        return (try? FutureMarkdown.decode(page.body)) ?? []
    }

    /// Explicit identities from the originating room, never the currently visible room.
    @MainActor func featuresService(project id: UUID, room roomID: UUID) -> FeaturesService? {
        guard environment.staging, savedConversation(roomID)?.projectID == id, savedProject(id) != nil else { return nil }
        return FeaturesService(file: FeatureBoardFile(root: directory.appendingPathComponent("Features"), projectID: id), context: { [weak self] in
            guard let self, self.environment.staging, self.savedConversation(roomID)?.projectID == id,
                  let project = self.savedProject(id) else { throw nativeFailure("Features Project is no longer available.") }
            let rooms = self.conversations.filter { $0.projectID == id }.map(\.id)
            return FeatureHostContext(participants: Self.liveTeam(project), rooms: rooms, discussionExists: { [weak self] link in
                guard let room = self?.savedConversation(link.roomID), room.projectID == id else { return false }
                return room.messages.contains { $0.id == link.messageID }
            }, tasks: { [weak self] room in
                guard let self, self.savedConversation(room)?.projectID == id else { throw nativeFailure("Task room is outside this Project.") }
                return try self.taskBoard(room).tasks().filter { $0.roomID == room.uuidString.lowercased() }
            }, receipt: { [weak self] room, workspace in
                guard let self, self.savedConversation(room)?.projectID == id else { return nil }
                return NativeTrustedWorkspaces.savedReceipt(storage: self.workspaceStorage.appendingPathComponent(room.uuidString.lowercased()), id: workspace)?.receipt
            }, review: { [weak self] room, receipt in
                guard let self, self.savedConversation(room)?.projectID == id else { throw nativeFailure("Review room is outside this Project.") }
                return try WorkspaceReviewLedger(root: self.workspaceStorage.appendingPathComponent(room.uuidString.lowercased() + "/Reviews")).approved(receipt)
            }, futureItems: { [weak self] in
                Set(self?.featureFutureItems(project: id).map(\.id) ?? [])
            }, buildReceipt: { [weak self] link, work in
                guard let self, let room = self.savedConversation(link.roomID), room.projectID == id,
                      let card = room.backgroundJobs?.first(where: { $0.id == link.jobID }),
                      card.workspaceID.uuidString.lowercased() == work.workspaceID.lowercased(),
                      card.phase == .completed, card.physicalChecked, card.physicalHold == nil,
                      card.progress.hasPrefix("Native Builder receipt "),
                      let receiptID = UUID(uuidString: String(card.progress.dropFirst("Native Builder receipt ".count))) else { throw nativeFailure("Background evidence needs this workspace's completed host job, with no physical hold.") }
                let path = try self.backgroundJobStorage(link.roomID).appendingPathComponent("builder-runs/" + receiptID.uuidString + "/receipt.json")
                guard path.standardizedFileURL.path == path.resolvingSymlinksInPath().path else { throw nativeFailure("Background receipt links refused.") }
                let fd = open(path.path, O_RDONLY | O_NOFOLLOW)
                guard fd >= 0 else { throw nativeFailure("Background receipt unavailable.") }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                var info = stat()
                guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1, info.st_size <= 2_097_152,
                      let receipt = try JSONSerialization.jsonObject(with: handle.readToEnd() ?? Data()) as? [String: Any],
                      (receipt["id"] as? String).flatMap(UUID.init(uuidString:)) == receiptID else { throw nativeFailure("Invalid background receipt.") }
                return receipt
            })
        })
    }
}
