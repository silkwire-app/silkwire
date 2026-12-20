import Foundation

// Independent adversarial checks against the real stage-1/2 components.
// Synthetic in-memory rooms only. No providers, filesystem fixtures or live data.
@MainActor final class ReviewRoomLibrary: RoomConversationAccess {
    var rooms: [UUID: Conversation] = [:]
    func savedConversation(_ id: UUID) -> Conversation? { rooms[id] }
    @discardableResult func updateConversation(_ id: UUID, _ change: (inout Conversation) -> Void) -> Bool {
        guard var room = rooms[id] else { return false }
        change(&room); rooms[id] = room; return true
    }
}

@main struct RoomOwnerReviewTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) }
            else { failures += 1; print("FAIL: " + label) }
        }
        func fixture(draft: String = "original", attachments: [Attachment] = []) -> (ReviewRoomLibrary, RoomWriteRouter, UUID) {
            let library = ReviewRoomLibrary()
            var room = Conversation(); room.recipient = "claude"; room.draft = draft; room.draftAttachments = attachments
            library.rooms[room.id] = room
            let router = RoomWriteRouter(owners: RoomOwners(), runs: RoomRunLedger(), access: library)
            router.owners.show(room.id)
            router.owners.owner(room.id)?.seats["claude"]?.state = "connected"
            return (library, router, room.id)
        }
        func begin(_ router: RoomWriteRouter, _ id: UUID, attachments: [Attachment] = []) throws -> String {
            guard let request = router.beginMessage(room: id, text: "original", attachments: attachments, fromDraft: true, participants: ["claude"]) else {
                throw NSError(domain: "RoomOwnerReviewTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Synthetic fixture could not begin its request"])
            }
            return request
        }

        // Stop must revoke permission now, without asserting physical action exit.
        do {
            let (library, router, id) = fixture()
            let request = try begin(router, id)
            check(router.dispatchSaved(room: id, request: request, stored: true), "Stop fixture dispatches once")
            let token = router.owners.owner(id)!.generation
            _ = router.receive(["type": "started", "agent": "claude", "requestId": request], room: id, generation: token)
            let key = router.run(id, "claude", request)
            check(router.runs.noteAction(key, summary: "synthetic action still executing"), "real ledger records an in-flight action")
            var decision: Bool? = nil
            check(router.runs.ask(RoomApproval(id: "review-stop-approval", run: key, summary: "synthetic")) { decision = $0 }, "Stop fixture has a waiting approval")
            var releasedBeforeEnd = false
            router.runsEnded = { if $0.releaseWheel.contains("claude") { releasedBeforeEnd = true } }
            check(router.stop(room: id), "Stop is accepted")
            check(decision == false, "Stop immediately denies the pending approval")
            check(!releasedBeforeEnd, "Stop does NOT release the desktop wheel before transport/action end confirmation")
            check(router.runs.isMidAction("claude"), "Stop preserves the in-flight action mark until confirmed exit")
            check(router.owners.owner(id)?.stopping == true && library.rooms[id]?.messages.last?.state == "interrupted", "Stop remains visible while awaiting transport confirmation")
            _ = router.receive(["type": "finished", "agent": "claude", "requestId": request, "status": "cancelled"], room: id, generation: token)
            _ = router.receive(["type": "settled", "requestId": request], room: id, generation: token)
            check(!router.owners.owner(id)!.busy, "Stop fixture explicitly settles before disposal")
        }

        // A repeated save completion must not send the same request twice.
        do {
            let (library, router, id) = fixture()
            var sends = 0
            router.command = { _, value in if value["action"] as? String == "send" { sends += 1 } }
            let request = try begin(router, id)
            check(router.dispatchSaved(room: id, request: request, stored: true), "first save completion dispatches")
            check(!router.dispatchSaved(room: id, request: request, stored: true), "repeated save completion is rejected")
            check(sends == 1, "one request produces exactly one transport send")
            check(library.rooms[id]?.messages.count == 2, "duplicate-dispatch probe retains its original synthetic transcript")
        }

        // Send already cleared the submitted draft. Text/attachments added again
        // before the asynchronous acceptance belong to a NEW composer revision.
        do {
            let note = Attachment(name: "review.txt", mimeType: "text/plain", data: Data("synthetic".utf8))
            let (library, router, id) = fixture(attachments: [note])
            let request = try begin(router, id, attachments: [note])
            check(library.rooms[id]?.draft.isEmpty == true, "Send consumes the submitted draft")
            check(router.dispatchSaved(room: id, request: request, stored: true), "draft fixture dispatches")
            library.rooms[id]?.draft = "original"
            library.rooms[id]?.draftAttachments = [note]
            let token = router.owners.owner(id)!.generation
            check(router.receive(["type": "accepted", "requestId": request], room: id, generation: token) == .applied, "asynchronous acceptance is applied")
            check(library.rooms[id]?.draft == "original", "acceptance preserves newly typed identical text")
            check(library.rooms[id]?.draftAttachments.map(\.id) == [note.id], "acceptance preserves an attachment explicitly re-added after Send")
        }

        print("REVIEW RESULT: \(checks) checks, \(failures) failures; failing checks are requested invariants, not patched production behavior")
        if failures > 0 { exit(1) }
    }
}
