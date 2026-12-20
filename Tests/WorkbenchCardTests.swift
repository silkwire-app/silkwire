import Foundation

@main struct WorkbenchCardTests {
    @MainActor static func main() throws {
        let args = CommandLine.arguments
        if args.count == 7, args[1] == "take" {
            let service = service(root: URL(fileURLWithPath: args[2]), project: UUID(uuidString: args[3])!, room: UUID(uuidString: args[4])!)
            let result = try service.take(args[5], actor: args[6], roomID: UUID(uuidString: args[4])!)
            print("\(result.taken ? "taken" : "occupied"):\(result.item.owner ?? "")")
            return
        }

        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("WorkbenchCardTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = UUID(), room = UUID()
        let service = service(root: root, project: project, room: room)
        func add(_ title: String, revision: Int) throws -> FeatureBoard {
            let item = FeatureItem(title: title, description: "Keep every outline.", acceptanceCriteria: ["Both outlines match"], status: .ready)
            return try service.save(.init(expectedRevision: revision, item: item, reason: "Agreed brief"), actor: "Jason", roomID: room)
        }
        let first = try add("Restore room outlines", revision: 0).items[0]
        _ = try add("Second card", revision: 1)
        _ = try add("Third card", revision: 2)

        func spawn(_ actor: String) throws -> (Process, Pipe) {
            let job = Process(), output = Pipe()
            job.executableURL = URL(fileURLWithPath: args[0])
            job.arguments = ["take", root.path, project.uuidString, room.uuidString, first.id, actor]
            job.standardOutput = output
            try job.run()
            return (job, output)
        }
        func read(_ result: (Process, Pipe)) throws -> String {
            let (job, output) = result
            job.waitUntilExit()
            guard job.terminationStatus == 0 else { throw nativeFailure("Competing synthetic teammate failed.") }
            let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(whereSeparator: \.isNewline)
            let reports = lines.filter { $0.hasPrefix("taken:") || $0.hasPrefix("occupied:") }
            guard let report = reports.first, reports.count == 1 else { throw nativeFailure("Expected one pickup report from a synthetic teammate.") }
            return String(report)
        }
        let codex = try spawn("codex"), claude = try spawn("claude")
        let messages = try [read(codex), read(claude)]
        var board = try service.read()
        let claimed = board.items[0]
        guard let owner = claimed.owner, Set(messages) == ["taken:\(owner)", "occupied:\(owner)"],
              claimed.status == .building, claimed.buildStart?.version == 1, board.revision == 4 else {
            throw nativeFailure("Expected one winner and the same owner in both replies. Got \(messages), revision \(board.revision).")
        }
        let retry = try service.take(first.id, actor: owner, roomID: room)
        guard !retry.taken, retry.item.owner == owner, retry.board.revision == board.revision else { throw nativeFailure("Retry must return the same build.") }
        print("PASS two independent processes take one Ready card, with one winner and an idempotent retry")

        let second = board.items[1], third = board.items[2]
        board = try service.reorder(third.id, onto: second.id, expected: board.revision, roomID: room)
        guard board.items[0] == claimed, board.queue.actionable.filter({ $0.status == .ready }).first?.id == third.id else {
            throw nativeFailure("Reordering changed a running build or failed to change what comes next.")
        }
        let other = owner == "codex" ? "claude" : "codex"
        let next = try service.perform(.init(action: "feature_take", query: "next"), actor: other, roomID: room, messageID: nil)
        guard next["item"] as? String == third.id, next["taken"] as? Bool == true else { throw nativeFailure("Taking next ignored saved order.") }
        board = try service.read()
        print("PASS reordering changes the next pick and leaves the existing build identical")

        var edited = claimed
        edited.description = "Keep every outline. Test focus changes in both themes."
        board = try service.save(.init(expectedRevision: board.revision, item: edited, reason: "Clarified the brief"), actor: other, roomID: room)
        let changed = board.items[0]
        guard changed.changedDuringBuild, changed.version == 2, changed.buildStart == claimed.buildStart,
              board.startedItem(changed)?.prompt == claimed.prompt, changed.prompt.contains("both themes") else {
            throw nativeFailure("A later edit changed the pinned prompt or was not flagged.")
        }
        edited = changed
        edited.checkedCriteria = [0]
        board = try service.save(.init(expectedRevision: board.revision, item: edited, reason: "Checked the outline"), actor: "Jason", roomID: room)
        guard board.items[0].checkedCriteria == [0], board.items[0].version == 2,
              board.items[0].prompt.contains("- Both outlines match") else {
            throw nativeFailure("Checks must persist without changing what the build started from.")
        }
        print("PASS a different teammate can edit the brief, the build flags the new version, and its original prompt stays available")
        print("PASS acceptance checks persist and appear in the plain-text prompt")
    }

    @MainActor private static func service(root: URL, project: UUID, room: UUID) -> FeaturesService {
        .init(file: .init(root: root, projectID: project), context: {
            FeatureHostContext(participants: ["codex", "claude"], rooms: [room],
                               discussionExists: { _ in false }, tasks: { _ in [] },
                               receipt: { _, _ in nil }, review: { _, _ in throw nativeFailure("No fixture review") })
        })
    }
}
