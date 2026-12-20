import Foundation

// Builder and private-workspace receipts land in the room they started in
// (docs/one-live-room-map.md, "Builder and private workspace results", and Codex's
// point on stage 3).
//
// Today `startBuilder` records no room: every Builder update looks for the Builder
// message in the on-screen `conversation`, so if it isn't there the final receipt is
// skipped while `builderRunning` still clears. A trusted workspace receipt is written
// to the on-screen room, and its chime is dropped if the room changed during the save.
//
// Here a Builder run records its room at start and every update is addressed to that
// room. Workspace receipts are addressed to the room whose session reported them, and a
// final one is reported with its room, so the chime and unread can follow it.
//
// The one-live-room lock stays: a running Builder holds its room (`RoomOwner.builderRunning`
// counts as working), exactly as `builderRunning` blocks `canChangeConversation` today.
// Not wired in; ConversationStore keeps its own Builder fields.

struct RoomBuilderRun: Equatable {
    let token: UUID
    let request: String
    let room: UUID
}

enum RoomBuilderUpdate: Equatable {
    case dropped
    /// The running receipt was written to its own room.
    case progress(room: UUID)
    /// The final receipt landed in its own room. The caller saves, then chimes for that room.
    case finished(room: UUID, request: String, state: String)
    /// Builder closed with no final receipt. Its message in its own room says so.
    case unconfirmed(room: UUID)
    case rejected(room: UUID)
}

enum RoomReceiptUpdate: Equatable {
    case ignored
    case progress(room: UUID, id: String)
    /// A final workspace receipt, saved into its own room. The chime and unread follow this room.
    case final(room: UUID, id: String, previouslyRunning: Bool)
    /// A retired room's final receipt updated its existing entry. Nothing was appended.
    case settled(room: UUID, id: String)
}

@MainActor final class RoomBuilderDesk {
    let owners: RoomOwners
    private weak var access: RoomConversationAccess?
    private(set) var run: RoomBuilderRun?
    private(set) var output = ""
    /// Receipt text. The store's Builder renderer goes here when this is wired in.
    var render: ([String: Any]) -> String = { receipt in
        "## Builder · " + (receipt["status"] as? String ?? "running") + "\n\n" + (receipt["message"] as? String ?? "")
    }
    static let receiptLimit = 8

    init(owners: RoomOwners, access: RoomConversationAccess) {
        self.owners = owners; self.access = access
    }
    var running: Bool { run != nil }

    // MARK: Builder

    /// Starts Builder in a room. Like the store, only in the on-screen room while it is idle
    /// and nothing else works (the lock), and only one Builder at a time.
    func start(room id: UUID, task: String, token: UUID = UUID(), request: String = UUID().uuidString.lowercased()) -> RoomBuilderRun? {
        guard run == nil, owners.mayStartWork(in: id), let owner = owners.owner(id), !owner.working,
              let access, let room = access.savedConversation(id), !room.archived,
              !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let started = RoomBuilderRun(token: token, request: request, room: id)
        guard access.updateConversation(id, { $0.messages.append(Message(author: "Builder", text: task, state: "sending", requestId: request, detail: "Preparing isolated build. No automatic replay.")) }) else { return nil }
        run = started; output = ""
        owner.builderRunning = true
        return started
    }

    /// A Builder event. Fenced by the run's token, then written to the run's own room.
    @discardableResult func receive(_ event: [String: Any], token: UUID) -> RoomBuilderUpdate {
        guard let run, run.token == token else { return .dropped }
        if event["type"] as? String == "builderRejected" {
            let detail = "Not started · " + (event["message"] as? String ?? "Request rejected.")
            editBuilderMessage(run) { $0.state = "failed"; $0.detail = detail }
            end(run)
            return .rejected(room: run.room)
        }
        guard let receipt = event["receipt"] as? [String: Any] else { return .dropped }
        let state = receipt["status"] as? String ?? "running"
        output = render(receipt)
        guard receipt["finishedAt"] as? String != nil else {
            editBuilderMessage(run) { $0.text = self.output }
            return .progress(room: run.room)
        }
        let text = output
        editBuilderMessage(run) { message in
            message.text = text
            message.state = ["completed", "review"].contains(state) ? "completed" : state == "stopped" ? "interrupted" : "failed"
            message.detail = "Review required · no automatic merge, push or deployment."
        }
        end(run)
        return .finished(room: run.room, request: run.request, state: state)
    }
    /// Builder's process ended. If no final receipt came, its own room's message says so.
    @discardableResult func ended(token: UUID) -> RoomBuilderUpdate {
        guard let run, run.token == token else { return .dropped }
        let detail = "Unconfirmed · Builder closed before a final receipt. Nothing reruns automatically."
        let text = output
        editBuilderMessage(run) { message in
            if !text.isEmpty { message.text = text }
            message.state = "unconfirmed"; message.detail = detail
        }
        end(run)
        return .unconfirmed(room: run.room)
    }
    /// Stop is offered on the Builder message in Builder's own room only.
    func canStop(_ message: Message, in room: UUID) -> Bool {
        guard let run, room == run.room, message.author == "Builder", message.requestId == run.request else { return false }
        return ["sending", "streaming"].contains(message.state)
    }
    private func end(_ finished: RoomBuilderRun) {
        owners.owner(finished.room)?.builderRunning = false
        run = nil
    }
    private func editBuilderMessage(_ run: RoomBuilderRun, _ edit: @escaping (inout Message) -> Void) {
        access?.updateConversation(run.room) { room in
            guard let i = room.messages.firstIndex(where: { $0.author == "Builder" && $0.requestId == run.request }) else { return }
            edit(&room.messages[i])
        }
    }

    // MARK: Private-workspace receipts

    /// A trusted workspace receipt from a room's own session (the router hands back
    /// `.unhandled("workspaceReceipt")` after fencing it by room and generation).
    @discardableResult func workspaceReceipt(_ e: [String: Any], room id: UUID, request: String) -> RoomReceiptUpdate {
        guard let owner = owners.owner(id), let receipt = e["receipt"] as? [String: Any], let receiptID = receipt["id"] as? String else { return .ignored }
        let previouslyRunning = owner.busy && owner.outgoing[request] != nil && owner.trustedReceipts[receiptID] != nil && owner.trustedReceipts[receiptID]?["finishedAt"] == nil
        owner.trustedReceipts[receiptID] = receipt
        if owner.trustedReceipts.count > Self.receiptLimit, let oldest = owner.trustedReceipts.keys.sorted().first(where: { $0 != receiptID }) {
            owner.trustedReceipts.removeValue(forKey: oldest)
        }
        let text = e["text"] as? String ?? NativeWorkspaceReceipt.text(receipt)
        let state = ConversationStore.builderMessageState(receipt["status"] as? String)
        access?.updateConversation(id) { room in
            if let i = room.messages.firstIndex(where: { $0.author == "Builder" && $0.requestId == receiptID }) {
                room.messages[i].text = text; room.messages[i].state = state
            } else {
                room.messages.append(Message(author: "Builder", text: text, state: state, requestId: receiptID, detail: "Private \(AppEdition.stagingWord)work · actual host evidence"))
            }
        }
        return receipt["finishedAt"] != nil ? .final(room: id, id: receiptID, previouslyRunning: previouslyRunning) : .progress(room: id, id: receiptID)
    }
    /// A retired session's final receipt (Stop during reconnect, disconnect or revoke)
    /// updates only the existing entry with that receipt ID in the room that ran it.
    /// Nothing is appended, nothing is resent, and an unfinished receipt changes nothing.
    @discardableResult func retiredReceipt(_ e: [String: Any], room id: UUID) -> RoomReceiptUpdate {
        guard let receipt = e["receipt"] as? [String: Any], let receiptID = receipt["id"] as? String, receipt["finishedAt"] != nil else { return .ignored }
        let state = ConversationStore.builderMessageState(receipt["status"] as? String)
        guard state != "streaming" else { return .ignored }
        let text = e["text"] as? String ?? NativeWorkspaceReceipt.text(receipt)
        var applied = false
        access?.updateConversation(id) { room in
            guard let i = room.messages.firstIndex(where: { $0.author == "Builder" && $0.requestId == receiptID }) else { return }
            room.messages[i].text = text; room.messages[i].state = state
            room.messages[i].detail = "Final private-workspace receipt, delivered after the room closed. Nothing was resent."
            applied = true
        }
        guard applied else { return .ignored }
        if owners.owner(id)?.trustedReceipts[receiptID] != nil { owners.owner(id)?.trustedReceipts[receiptID] = receipt }
        return .settled(room: id, id: receiptID)
    }
}
