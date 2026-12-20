import Foundation

// Room-owner wiring, piece 4: what a finished reply leaves behind (its question, REMEMBER notes,
// Future update, Alexandria write and the briefing refresh) is captured in the room it belongs to,
// and saved in that room's Project, even while another room is on screen.
//
// Room A (Project A) is on screen. Room B (Project B) is hidden. Eve is on B's roster only, so a
// capture that used the on-screen room's roster or Project could not save her writes in B.
@main struct RoomCaptureWiringTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    static func bytes<T: Encodable>(_ value: T?) -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)) ?? Data()
    }
    static func json<T: Encodable>(_ value: T) -> String {
        String(data: try! JSONEncoder().encode(value), encoding: .utf8)!
    }
    @MainActor static func main() throws {
        let root = SilkwireTemporary.directory.appendingPathComponent("RoomCaptureWiringTests-" + UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        var roomA = UUID(), roomB = UUID(), projectA = UUID(), projectB = UUID()
        var aBefore = Data(), paBefore = Data()
        let request = UUID().uuidString.lowercased()
        let note = "Project B keeps its own memory."
        let planned = FutureItem(title: "Ship B's plan from B")
        do {
            let store = ConversationStore(directory: root)
            roomA = store.conversation.id
            projectA = store.activeProject!.id
            // Project A has its own Future page, and Eve isn't on its roster.
            let futureA = store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: FutureStore.pageTitle, body: try FutureMarkdown.encode([FutureItem(title: "A's plan")]), baseRevision: nil)
            precondition({ if case .saved = futureA { return true }; return false }(), "fixture: A's Future page")
            precondition(store.updateProject(projectA) { $0.participants = ["claude", "codex"] }, "fixture: A's roster")
            precondition(store.createProject(Project(name: "Project B", participants: ["eve", "claude"]), reconnect: false), "fixture: Project B")
            roomB = store.conversation.id
            projectB = store.activeProject!.id
            guard case .saved(let futureB) = store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: FutureStore.pageTitle, body: try FutureMarkdown.encode([FutureItem(title: "B's old plan")]), baseRevision: nil) else { fatalError("fixture: B's Future page") }

            // Eve's finished reply in B: a question, a Future update, an Alexandria write and a note.
            struct FutureProposal: Encodable { var pageID: UUID; var baseRevision: Int; var items: [FutureItem] }
            let reply = "Plan updated.\n"
                + "<<UPDATE_FUTURE " + json(FutureProposal(pageID: futureB.id, baseRevision: futureB.revision, items: [planned])) + ">>\n"
                + "<<UPDATE_ALEXANDRIA " + json(["section": "shared", "title": "B Decisions Log", "body": "Decided in room B."]) + ">>\n"
                + "<<REMEMBER " + json(["kind": "decision", "text": note]) + ">>\n"
                + "<<ASK_JASON " + json(["question": "Ship B first?"]) + ">>"
            store.conversation.messages.append(Message(author: names["eve"]!, text: reply, state: "completed", requestId: request))
            precondition(store.selectConversation(roomA, reconnect: false) && store.conversation.id == roomA, "fixture: A on screen, B hidden")
            precondition(store.conversations.contains { $0.id == roomB }, "fixture: B is a saved, hidden room")
            aBefore = bytes(store.savedConversation(roomA)); paBefore = bytes(store.savedProject(projectA))
            func aUntouched() -> Bool {
                store.conversation.id == roomA && bytes(store.savedConversation(roomA)) == aBefore && bytes(store.savedProject(projectA)) == paBefore
            }

            // What receiveEvent does for a completed reply, addressed to B.
            store.captureAsk(room: roomB, request: request, agent: "eve")
            let capture = store.captureMemory(room: roomB, request: request, agent: "eve", persist: false)
            let saved = store.savedConversation(roomB)?.messages.last { $0.requestId == request }
            let pb = store.savedProject(projectB)
            let library = pb?.library ?? []

            check(saved?.ask?.question == "Ship B first?" && saved?.text.contains("ASK_JASON") == false && aUntouched(),
                  "the question in hidden B's reply moves to B's stripe; A and its Project are unchanged")
            check(pb?.memory?.contains { $0.text == note && $0.author == names["eve"]! } == true && aUntouched(),
                  "B's REMEMBER note is saved in B's Project, not the on-screen room's")
            check(capture?.room == roomB && capture?.project == projectB && capture?.notes.map(\.text) == [note],
                  "the capture names B and B's Project")
            let futurePage = library.first { $0.id == futureB.id }
            check(futurePage?.revision == futureB.revision + 1 && (try? FutureMarkdown.decode(futurePage?.body ?? ""))?.map(\.id) == [planned.id] && aUntouched(),
                  "B's Future update saves B's Future page; A's Future page is unchanged")
            check(library.contains { $0.title == "B Decisions Log" && $0.body == "Decided in room B." && $0.createdBy == names["eve"]! } && aUntouched(),
                  "B's Alexandria write lands in B's Project, under B's roster (Eve is not on A's)")
            check(saved.map { !$0.text.contains("<<") && $0.text.hasPrefix("Plan updated.") } == true
                  && saved?.detail?.contains("Future saved in Alexandria · \(names["eve"]!)") == true
                  && saved?.detail?.contains("Saved Alexandria · B Decisions Log") == true && aUntouched(),
                  "B's reply loses its markers and shows the saved notices")
            let recent = library.first { $0.title == ProjectMemory.recentTitle }?.body ?? ""
            check(recent.contains(note) && recent.contains(roomB.uuidString) && recent.contains(request)
                  && library.contains { ProjectMemory.isRecord($0) && $0.body.contains(request) } && aUntouched(),
                  "B's briefing records the note with B's room and request as its source")

            // The briefing refresh, called directly: by room and Project, and by a capture.
            let direct = MemoryNote(kind: "build", text: "Refreshed for B only.", author: "Claude")
            check(store.refreshProjectMemory(room: roomB, project: projectB, adding: [direct], sourceRequest: "refresh-b", persist: false)
                  && store.savedProject(projectB)?.library?.contains { $0.body.contains(direct.text) && $0.body.contains("refresh-b") } == true && aUntouched(),
                  "refreshProjectMemory(room:project:) refreshes B's briefing while A is on screen")
            let carried = MemoryNote(kind: "decision", text: "Carried by B's capture.", author: "Claude")
            check(store.refreshProjectMemory(RoomMemoryCapture(room: roomB, project: projectB, request: "capture-b", agent: "claude", messageID: UUID(), notes: [carried]), persist: false)
                  && store.savedProject(projectB)?.library?.contains { $0.body.contains(carried.text) && $0.body.contains("capture-b") } == true && aUntouched(),
                  "refreshProjectMemory(capture) takes its room and Project from the capture")
            let pbBefore = bytes(store.savedProject(projectB))
            let stray = MemoryNote(kind: "decision", text: "Must not land anywhere.", author: "Claude")
            check(!store.refreshProjectMemory(room: roomA, project: projectB, adding: [stray], sourceRequest: "mismatch", persist: false)
                  && bytes(store.savedProject(projectB)) == pbBefore && aUntouched(),
                  "a room is never refreshed into another room's Project")
            precondition(store.save(), "fixture: the captures save before the reopen")
        }
        do {
            let reopened = ConversationStore(directory: root)
            let saved = reopened.savedConversation(roomB)?.messages.last { $0.requestId == request }
            let library = reopened.savedProject(projectB)?.library ?? []
            check(saved?.ask?.question == "Ship B first?" && reopened.savedProject(projectB)?.memory?.contains { $0.text == note } == true
                  && library.contains { $0.title == "B Decisions Log" } && bytes(reopened.savedProject(projectA)) == paBefore
                  && bytes(reopened.savedConversation(roomA)) == aBefore,
                  "after a reopen, B keeps its captures and A and its Project are still unchanged")
        }
        print("RoomCaptureWiringTests: \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
