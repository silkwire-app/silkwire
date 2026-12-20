import Foundation

// The store tells Computer Control which rooms exist, so an approval can be allowed only for a
// real, open room: never an archived or unknown one, whichever room is on screen.
/// Never asked to act: this suite only checks which rooms the store reports as open.
@MainActor private final class IdleDriver: ComputerDriving {
    var backendName = "idle"
    var lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "None", bundleID: nil, windowTitle: nil) }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("not used") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { throw nativeFailure("not used") }
}

@main struct RoomTitleHookTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    @MainActor static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RoomTitleHookTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control"), driver: IdleDriver(), live: false, initialIdle: 3600)
        let store = ConversationStore(directory: root.appendingPathComponent("Library"), computer: center)
        guard let lookup = center.roomTitle else { check(false, "the store installs the room lookup"); exit(1) }
        check(true, "the store installs the room lookup")
        let first = store.conversation.id, firstTitle = store.conversation.title
        check(store.newConversation(title: "Second room", reconnect: false), "a second room exists")
        let second = store.conversation.id
        check(lookup(first) == firstTitle, "a room that is not on screen is found by its own title")
        check(lookup(second) == "Second room", "the on-screen room is found by its title")
        check(lookup(UUID()) == nil, "an unknown room is not found")
        check(store.selectConversation(first, reconnect: false) && store.archiveConversation(second), "the second room is archived")
        check(lookup(second) == nil, "an archived room no longer counts as open")
        print("RoomTitleHookTests: \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
