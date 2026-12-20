import Foundation

// Run with: swift Scripts/test.swift RoomOrderInvariantTests
// All fixtures are synthetic. Only the temporary directory name is random: IDs,
// timestamps, PRNG and operation choices are fixed for reproducible failure traces.
@main struct RoomOrderInvariantTests {
    struct Failure: Error, CustomStringConvertible { let description: String }

    // SplitMix64: explicit wrapping arithmetic, independent of Swift's randomized Hasher.
    struct Generator {
        var state: UInt64
        mutating func index(_ count: Int) -> Int {
            precondition(count > 0)
            state &+= 0x9e3779b97f4a7c15
            var value = state
            value = (value ^ (value >> 30)) &* 0xbf58476d1ce4e5b9
            value = (value ^ (value >> 27)) &* 0x94d049bb133111eb
            return Int((value ^ (value >> 31)) % UInt64(count))
        }
    }

    static func id(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012llX", UInt64(number)))!
    }
    static let project: Project = {
        var value = Project()
        value.id = id(1); value.name = "Synthetic room-order project"
        return value
    }()
    static func room(_ number: Int) -> Conversation {
        var value = Conversation()
        value.id = id(1000 + number); value.projectID = project.id
        value.title = "R\(number)"
        value.createdAt = Date(timeIntervalSince1970: 1_700_000_000 + Double(number))
        value.updatedAt = value.createdAt
        var message = Message(author: "Claude", text: "Synthetic completed body \(number)", state: "completed")
        message.id = id(100_000 + number); message.createdAt = value.createdAt
        value.messages = [message]
        return value
    }

    final class Scenario {
        let name: String
        let root: URL
        let media: FolderMedia
        var writer: SQLiteWorkspacePersister?
        var workspace: ConversationWorkspace
        var trace: [String] = []
        var failures: [String] = []
        var saves = 0
        var checks = 0

        init(_ name: String) throws {
            self.name = name
            root = FileManager.default.temporaryDirectory.appendingPathComponent("RoomOrderInvariant-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            media = FolderMedia(directory: root.appendingPathComponent("Media"))
            workspace = ConversationWorkspace(activeID: room(0).id, conversations: [], projects: [project])
            do {
                writer = try SQLiteWorkspacePersister(database: LibraryDatabase(url: root.appendingPathComponent("Library.sqlite")), media: media)
            } catch {
                try? FileManager.default.removeItem(at: root)
                throw error
            }
        }
        deinit {
            writer = nil
            try? FileManager.default.removeItem(at: root)
        }
        var database: LibraryDatabase { writer!.database }
        func titles(_ rooms: [Conversation]) -> String { rooms.map(\.title).joined(separator: ",") }
        func check(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition { failures.append("step \(trace.count): \(message)") }
        }

        // Never load through writer here: load() primes its detector and can mask an
        // incorrectly confirmed order. The oracle is the requested/model order, never
        // an order obtained from the database under test.
        func verify(_ expected: [Conversation]) throws {
            let rows = try database.rows("SELECT id, position, title, rowid FROM conversations ORDER BY position, rowid")
            let positions = rows.compactMap { $0[1] as? Int }
            let diagnostic = rows.map { "\($0[2] ?? "?")@\($0[1] ?? "?")(rowid=\($0[3] ?? "?"))" }.joined(separator: ",")
            check(rows.count == expected.count, "committed room count; expected \(expected.count), actual \(diagnostic)")
            check(positions.count == rows.count && Set(positions).count == rows.count,
                  "every committed position must be an integer and unique; actual \(diagnostic)")
            check(positions == Array(0..<rows.count), "positions must be contiguous from zero; actual \(diagnostic)")
            check(rows.compactMap { $0[0] as? String } == expected.map { $0.id.uuidString },
                  "SQL order expected [\(titles(expected))]; actual \(diagnostic)")

            let reader = try SQLiteWorkspacePersister(database: LibraryDatabase(url: root.appendingPathComponent("Library.sqlite")), media: media)
            guard let loaded = try reader.load() else { throw Failure(description: "saved workspace disappeared") }
            try loaded.validate()
            check(loaded.conversations.map(\.id) == expected.map(\.id),
                  "reload order expected [\(titles(expected))], actual [\(titles(loaded.conversations))]")
            for wanted in expected {
                let actual = loaded.conversations.first { $0.id == wanted.id }
                check(actual?.draft == wanted.draft, "\(wanted.title) draft must round-trip")
                check(actual?.messages == wanted.messages, "\(wanted.title) completed messages must survive or delete according to revision")
            }
        }

        func save(_ operation: String, revision: UInt64, expected: [Conversation]? = nil) throws {
            let committed = expected ?? workspace.conversations
            trace.append("\(operation); revision=\(revision); snapshot=[\(titles(workspace.conversations))]; expected=[\(titles(committed))]")
            try writer!.persist(workspace, revision: revision)
            saves += 1
            try verify(committed) // Check before any other save can repair a gap/collision.

            // Repeating the exact snapshot must not conceal an earlier ordering error.
            // In the stale-deletion case the pending deletion is retried at the same
            // stale revision, rather than accidentally completing it in this check.
            trace.append("unchanged save; revision=\(revision); expected=[\(titles(committed))]")
            try writer!.persist(workspace, revision: revision)
            saves += 1
            try verify(committed)
        }

        func reopen(expected: [Conversation]) throws {
            trace.append("close writer/database and reopen; expected=[\(titles(expected))]; revision counter restarts")
            writer = nil // Release the last long-lived database connection, too.
            writer = try SQLiteWorkspacePersister(database: LibraryDatabase(url: root.appendingPathComponent("Library.sqlite")), media: media)
            guard let loaded = try writer!.load() else { throw Failure(description: "reopen lost the workspace") }
            check(loaded.conversations.map(\.id) == expected.map(\.id), "reopened writer must load the expected order")
            try verify(expected)
            // Deliberately retain the model snapshot, not the actual loaded order.
        }

        func report() -> Bool {
            if failures.isEmpty {
                print("PASS: \(name): \(saves) saves, \(checks) checks")
                return true
            }
            print("FAIL: \(name): \(failures.count) failures")
            print("Operation sequence (replay this named scenario/seed):")
            for (index, operation) in trace.enumerated() { print("  \(index + 1). \(operation)") }
            for failure in failures { print("  FAIL: \(failure)") }
            return false
        }
    }

    // Regression for 71928f5 (before fix 4): after a stale deletion was refused,
    // completing it could leave a gap. A later draft-only save wrote a snapshot
    // index into that gap, collided with another room and reordered the reload.
    // Reverse insertion ensures rowid tie-breaking cannot accidentally look correct.
    static func completedDeletion(_ s: Scenario, removedIndex: Int, reopenPending: Bool) throws {
        let rooms = (0..<5).map(room)
        for value in rooms.reversed() {
            s.workspace.conversations.append(value)
            s.workspace.activeID = s.workspace.conversations[0].id
            try s.save("insert \(value.title) in reverse physical order", revision: UInt64(s.workspace.conversations.count))
        }
        s.workspace.conversations = rooms
        s.workspace.activeID = rooms[0].id
        try s.save("reorder to R0,R1,R2,R3,R4", revision: 6)
        s.workspace.conversations[removedIndex].messages[0].text = "Synthetic protected completed reply"
        try s.save("protect \(rooms[removedIndex].title) with newer message", revision: 100)
        let retained = s.workspace.conversations
        let removed = s.workspace.conversations.remove(at: removedIndex)
        s.workspace.activeID = s.workspace.conversations[0].id
        try s.save("stale deletion of \(removed.title) must be refused", revision: 50, expected: retained)
        s.check(try s.database.savedRevision(of: removed.messages[0].id.uuidString) == 100,
                "stale deletion must retain the protected revision 100")
        s.check(s.writer!.refusedMessageIDs.contains(removed.messages[0].id), "stale deletion must actually exercise refusal")

        if reopenPending {
            try s.reopen(expected: retained)
            // The new writer adds the saved revision base (100) to counter 1.
            try s.save("complete pending deletion after reopen", revision: 1)
        } else {
            try s.save("complete earlier-refused deletion on the same writer", revision: 101)
        }
        s.check(try s.database.savedRevision(of: removed.messages[0].id.uuidString) == nil,
                "newer deletion must really remove the protected message")
        // Touch the last survivor FIRST: its snapshot index used to collide with
        // the preceding row. Ascending edits could fill the gap before testing
        // that collision. Then exercise every other survivor, strictly draft-only.
        for (offset, index) in s.workspace.conversations.indices.reversed().enumerated() {
            s.workspace.conversations[index].draft = "Synthetic draft after deletion \(index)"
            try s.save("draft-only edit of \(s.workspace.conversations[index].title)", revision: UInt64(102 + offset))
        }
        try s.reopen(expected: s.workspace.conversations)
        s.workspace.conversations[0].draft += " after reopen"
        try s.save("draft-only edit after reopen", revision: 1)
    }

    static func seededSequence(_ s: Scenario, seed: UInt64) throws {
        var random = Generator(state: seed)
        var nextRoom = 0
        var revision: UInt64 = 0
        // Every seed exercises all operations repeatedly; choices of insertion
        // points, permutations, protected rooms and draft targets are seeded.
        for cycle in 0..<16 {
            for _ in 0..<2 {
                let value = room(nextRoom); nextRoom += 1
                let index = random.index(s.workspace.conversations.count + 1)
                s.workspace.conversations.insert(value, at: index)
                s.workspace.activeID = s.workspace.conversations[0].id
                revision += 1
                try s.save("cycle \(cycle): insert \(value.title) at \(index)", revision: revision)
            }
            let oldOrder = s.workspace.conversations.map(\.id)
            for i in stride(from: s.workspace.conversations.count - 1, through: 1, by: -1) {
                s.workspace.conversations.swapAt(i, random.index(i + 1))
            }
            if s.workspace.conversations.map(\.id) == oldOrder { s.workspace.conversations.swapAt(0, 1) }
            revision += 1
            try s.save("cycle \(cycle): seeded reorder", revision: revision)

            let target = random.index(s.workspace.conversations.count)
            s.workspace.conversations[target].messages[0].text += " protected in cycle \(cycle)"
            revision += 100
            try s.save("cycle \(cycle): newer completed message in \(s.workspace.conversations[target].title)", revision: revision)
            let retained = s.workspace.conversations
            let removed = s.workspace.conversations.remove(at: target)
            s.workspace.activeID = s.workspace.conversations[0].id
            try s.save("cycle \(cycle): stale deletion of \(removed.title)", revision: revision - 50, expected: retained)
            s.check(try s.database.savedRevision(of: removed.messages[0].id.uuidString) != nil,
                    "stale deletion must keep \(removed.title)'s message")
            revision += 1
            try s.save("cycle \(cycle): newer deletion of \(removed.title)", revision: revision)
            s.check(try s.database.savedRevision(of: removed.messages[0].id.uuidString) == nil,
                    "newer deletion must remove \(removed.title)'s message")

            let draftIndex = random.index(s.workspace.conversations.count)
            s.workspace.conversations[draftIndex].draft = "Synthetic cycle \(cycle) draft"
            revision += 1
            try s.save("cycle \(cycle): draft-only edit of \(s.workspace.conversations[draftIndex].title)", revision: revision)
            try s.reopen(expected: s.workspace.conversations)
            revision = 1
            try s.save("cycle \(cycle): unchanged snapshot after reopen", revision: revision)
            s.workspace.conversations[draftIndex].draft += " reopened"
            revision += 1
            try s.save("cycle \(cycle): draft-only edit after reopen", revision: revision)
        }
    }

    static func main() {
        setbuf(stdout, nil)
        var failed = 0
        var total = 0
        func run(_ name: String, _ body: (Scenario) throws -> Void) {
            total += 1
            do {
                let scenario = try Scenario(name)
                do { try body(scenario) }
                catch { scenario.failures.append("step \(scenario.trace.count): threw \(error)") }
                if !scenario.report() { failed += 1 }
            } catch {
                failed += 1
                print("FAIL: \(name): fixture initialization threw \(error)")
            }
        }
        for index in 0..<5 {
            run("completed deletion at index \(index), same writer") {
                try completedDeletion($0, removedIndex: index, reopenPending: false)
            }
        }
        run("pending deletion across reopen") { try completedDeletion($0, removedIndex: 0, reopenPending: true) }
        for seed: UInt64 in [0, 1, 0x5EED_C0DE, 0xDEAD_BEEF_CAFE_BABE] {
            run("seed 0x\(String(seed, radix: 16))") { try seededSequence($0, seed: seed) }
        }
        print("RoomOrderInvariantTests: \(total - failed) scenarios passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
