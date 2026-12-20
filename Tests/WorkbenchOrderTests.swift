import Foundation

/// Workbench 6: the drawer's groups and Jason's drag order, saved to the board and read back
/// by a fresh process-independent file handle (the same path the drawer's drop uses).
@main struct WorkbenchOrderTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var count = 0
        func check(_ condition: Bool, _ label: String) { count += 1; guard condition else { fatalError("FAIL " + label) }; print("PASS " + label) }
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("WorkbenchOrder-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = UUID(), room = UUID()
        let context = FeatureHostContext(participants: ["codex", "claude"], rooms: [room], discussionExists: { _ in false },
                                         tasks: { _ in [] }, receipt: { _, _ in nil }, review: { _, _ in [:] })
        let file = FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project)
        let service = FeaturesService(file: file, context: { context })
        func card(_ id: String, _ title: String, _ status: FeatureStatus, owner: String? = nil, priority: FeaturePriority? = nil,
                  parked: Bool? = nil, installed: Bool = false) -> FeatureItem {
            FeatureItem(id: id, title: title, description: title + ".", acceptanceCriteria: ["Works"], status: status, owner: owner,
                        installation: installed ? .init(state: .installed, locations: ["Silkwire Staging"]) : .init(), priority: priority, parked: parked)
        }
        var polish = card("F000001", "Workbench polish", .ready, owner: "codex")
        // Jason already sent this prompt to Codex's room, so Codex is up (an unsent Ready card is Jason's to send).
        polish.sentPrompts = [FeatureSentPrompt(roomID: room, messageID: UUID(), to: "codex", version: 1, at: Date())]
        let mine = card("F000002", "Write the brief", .proposed)
        let settings = card("F000003", "Settings redesign", .building, owner: "claude", priority: .high)
        let review = card("F000004", "Onboarding", .review, owner: "codex")
        let parked = card("F000005", "Terminal in drawer", .ready, parked: true)
        let shipped = card("F000006", "Marketing site", .done, installed: true)
        let accepted = card("F000007", "Release readiness", .done)
        _ = try file.update { board in
            board.items = [polish, mine, settings, review, parked, shipped, accepted]
            board.nextID = 8; board.revision = 1
        }
        func active(_ board: FeatureBoard) -> [String] { board.drawerGroups.active.map(\.id) }
        var board = try service.read()
        check(active(board) == ["F000007", "F000002", "F000003", "F000004", "F000001"],
              "Jason-up cards lead Active; the rest go by priority, then later stage")
        check(board.drawerGroups.parked.map(\.id) == ["F000005"] && board.drawerGroups.installed.map(\.id) == ["F000006"],
              "Parked and Installed are their own groups; accepted work without an installation stays Active")
        check(accepted.stageIndex == 4 && accepted.jasonIsUp && shipped.stageIndex == 5 && !shipped.jasonIsUp, "accepted but not installed is Ready for you, with Jason up")

        // Drag Workbench polish onto Settings redesign: it takes that place.
        board = try service.reorder("F000001", onto: "F000003", expected: board.revision, roomID: room)
        check(active(board) == ["F000007", "F000002", "F000001", "F000003", "F000004"], "dragging a card changes the order")
        let reopened = try FeatureBoardFile(root: root.appendingPathComponent("Features"), projectID: project).read()
        check(active(reopened) == active(board) && reopened.listOrder?.isEmpty == false, "the new order survives reopening the board")

        // Dragging onto a card where Jason is up still leaves Jason's cards on top.
        board = try service.reorder("F000004", onto: "F000002", expected: board.revision, roomID: room)
        check(active(board) == ["F000007", "F000002", "F000004", "F000001", "F000003"], "cards where Jason is up stay on top; the dragged card leads the rest")

        // A card can't be dragged into another group.
        let before = board.revision
        board = try service.reorder("F000001", onto: "F000005", expected: board.revision, roomID: room)
        check(board.revision == before && board.drawerGroups.parked.map(\.id) == ["F000005"], "dropping onto another group changes nothing")

        // A teammate's later edit keeps Jason's order.
        var edited = board.items.first { $0.id == "F000001" }!
        edited.description = "Tidy the drawer rows."
        board = try service.save(.init(expectedRevision: board.revision, item: edited, reason: "Clarified"), actor: "claude", roomID: room)
        check(active(board) == ["F000007", "F000002", "F000004", "F000001", "F000003"], "edits don't reshuffle the drag order")

        // Screenshot roles and captions; older cards decode unchanged.
        var result = FeatureScreenshot(sha256: String(repeating: "a", count: 64), name: "Image 11-21-26 at 6.01\u{202F}AM.png", byteCount: 10)
        result.role = .result
        let reference = FeatureScreenshot(sha256: String(repeating: "b", count: 64), name: "sketch.png", byteCount: 10)
        let json = String(decoding: try JSONEncoder().encode([result, reference]), as: UTF8.self)
        let decoded = try JSONDecoder().decode([FeatureScreenshot].self, from: Data(json.utf8))
        check(decoded[0].isResult && !decoded[1].isResult && json.components(separatedBy: "\"role\"").count == 2,
              "result screenshots save their role; references stay in the old format")
        check(result.caption == "Image 11-21-26 at 6.01\u{202F}AM" && reference.caption == "sketch", "captions drop the image extension, never truncated mid-name")
        let legacy = #"{"id":"F000009","title":"Old","description":"","acceptanceCriteria":["x"],"status":"Review","blocker":"","dependencies":[],"discussions":[],"installation":{"state":"unknown","locations":[],"note":""},"jasonDecision":"","agentProposal":"","acceptanceConfirmed":false}"#
        let old = try JSONDecoder().decode(FeatureItem.self, from: Data(legacy.utf8))
        check(old.reviewer == nil && old.upNext == "reviewer" && WorkbenchUpLabel.text(old) == "Reviewer is up", "older cards decode without a reviewer")
        print("WorkbenchOrderTests: \(count) checks passed")
    }
}
