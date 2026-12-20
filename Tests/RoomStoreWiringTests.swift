import Foundation

// Room-owner wiring, step 1: the real store serves the room components. A write addressed to a
// room that is not on screen lands in that room only; a Project edit by id changes that Project only.
@main struct RoomStoreWiringTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    @MainActor static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RoomStoreWiringTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var second = UUID(), project = UUID()
        do {
        let store = ConversationStore(directory: root)
        let access: RoomConversationAccess = store
        let projectAccess: RoomProjectAccess = store
        let first = store.conversation.id
        check(store.newConversation(reconnect: false), "a second room can be created")
        second = store.conversation.id
        check(second != first && store.selectConversation(first, reconnect: false) && store.conversation.id == first, "back on the first room")
        check(access.updateConversation(second) { $0.draft = "written while hidden" }, "a hidden room accepts a write by id")
        check(access.savedConversation(second)?.draft == "written while hidden" && store.conversation.draft != "written while hidden", "the write lands in the hidden room only")
        project = store.activeProject!.id
        let participants = store.activeProject!.participants
        check(projectAccess.updateProject(project) { $0.name = "Renamed by id" }, "a Project edit by id is accepted")
        check(projectAccess.savedProject(project)?.name == "Renamed by id" && store.activeProject?.participants == participants, "it changes that field only")
        check(!projectAccess.updateProject(UUID()) { $0.name = "x" }, "an unknown Project is refused")
        check(store.save(), "the edits save")
        }
        do {
            let reopened = ConversationStore(directory: root)
            check(reopened.savedConversation(second)?.draft == "written while hidden" && reopened.savedProject(project)?.name == "Renamed by id", "both edits survive a reopen")
        }
        print("RoomStoreWiringTests: \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
