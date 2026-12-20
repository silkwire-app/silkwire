import Foundation

// Recovery after a real crash (Eve's migration gate): a separate process saves messages with
// attachments as fast as it can and is killed with SIGKILL partway through, several times at
// different moments. After each kill the library must reopen cleanly, keep every save the
// process had reported as finished, contain no half-saved message, and keep search in step.
@main struct LibraryCrashTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    static func payload(_ index: Int) -> Data { Data(repeating: UInt8(index % 251), count: 2048 + index) }

    /// Child mode: save forever, printing the number of each finished save.
    static func runChild(_ folder: URL) throws -> Never {
        let database = try LibraryDatabase(url: folder.appendingPathComponent("Library.sqlite"))
        let media = FolderMedia(directory: folder.appendingPathComponent("Media"))
        try database.saveConversation(["id": "C", "title": "Crash test"], position: 0)
        var index = 0
        while true {
            try database.saveMessage(["id": "M\(index)", "author": "Eve", "text": "message number \(index)",
                                      "attachments": [["id": "A\(index)", "name": "file.bin", "data": payload(index).base64EncodedString()]]],
                                     conversationID: "C", seq: index, media: media)
            FileHandle.standardOutput.write(Data("\(index)\n".utf8))
            index += 1
        }
    }

    static func main() throws {
        if let child = ProcessInfo.processInfo.environment["SILKWIRE_CRASH_CHILD"] { try runChild(URL(fileURLWithPath: child)) }
        if let target = ProcessInfo.processInfo.environment["SILKWIRE_CRASH_IMPORT"], let source = ProcessInfo.processInfo.environment["SILKWIRE_CRASH_SOURCE"] {
            try LibraryLayout.importLibrary(try Data(contentsOf: URL(fileURLWithPath: source)), into: URL(fileURLWithPath: target))
            exit(0)
        }

        guard let executable = Bundle.main.executableURL else { print("FAIL: cannot find the test executable"); exit(1) }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryCrashTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }

        let delays: [UInt32] = [150_000, 400_000, 900_000]
        var allSurvived = true, noneHalfSaved = true, allClean = true, searchInStep = true, sawWork = true
        for (round, delay) in delays.enumerated() {
            let folder = base.appendingPathComponent("Round\(round)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = executable
            var environment = ProcessInfo.processInfo.environment
            environment["SILKWIRE_CRASH_CHILD"] = folder.path
            process.environment = environment
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            usleep(delay)
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let reported = output.split(separator: "\n").compactMap { Int($0) }.max() ?? -1
            if reported < 1 { sawWork = false }

            let database = try LibraryDatabase(url: folder.appendingPathComponent("Library.sqlite"))
            let media = FolderMedia(directory: folder.appendingPathComponent("Media"))
            let integrity = try database.rows("PRAGMA integrity_check").first?.first as? String
            if integrity != "ok" { allClean = false }
            if (try? database.exec("INSERT INTO message_search(message_search) VALUES('integrity-check')")) == nil { searchInStep = false }
            // messages(in:) re-reads every attachment and checks its fingerprint; it throws on
            // any missing or damaged file.
            guard let saved = try? database.messages(in: "C", media: media) else { noneHalfSaved = false; continue }
            if saved.count < reported + 1 { allSurvived = false }
            for (index, message) in saved.enumerated() {
                let attachments = message["attachments"] as? [[String: Any]] ?? []
                let bytes = (attachments.first?["data"] as? String).flatMap { Data(base64Encoded: $0) }
                if message["id"] as? String != "M\(index)" || attachments.count != 1 || bytes != payload(index) { noneHalfSaved = false }
            }
            let found = try database.search("number", limit: 100_000).count
            if found != saved.count { searchInStep = false }
            print("ROUND \(round): killed after \(reported + 1) reported saves; \(saved.count) messages recovered")
        }
        // The one-time move itself is killed partway: the real library name must never hold a
        // half-built library, and the next attempt must clean up and finish correctly.
        var messages: [[String: Any]] = []
        for index in 0..<300 {
            messages.append(["id": "M\(index)", "author": "Jason", "text": "import message \(index)",
                             "attachments": [["id": "A\(index)", "name": "shot.png", "data": Data(repeating: UInt8(index % 251), count: 16_384 + index).base64EncodedString()]]])
        }
        let workspace: [String: Any] = ["version": 1, "projects": [["id": "P1", "name": "Big"]],
                                        "conversations": [["id": "C1", "title": "Big room", "projectID": "P1", "messages": messages]]]
        let source = base.appendingPathComponent("workspace.json")
        try JSONSerialization.data(withJSONObject: workspace).write(to: source)
        let original = try Data(contentsOf: source)
        var neverHalfBuilt = true, retryFinishes = true, leftoversCleared = true, killedMidMove = false
        for (round, delay) in ([200_000, 600_000] as [UInt32]).enumerated() {
            let parent = base.appendingPathComponent("Move\(round)")
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let target = parent.appendingPathComponent("Library")
            let process = Process()
            process.executableURL = executable
            var environment = ProcessInfo.processInfo.environment
            environment["SILKWIRE_CRASH_IMPORT"] = target.path
            environment["SILKWIRE_CRASH_SOURCE"] = source.path
            process.environment = environment
            try process.run()
            usleep(delay)
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            let presentAfterKill = FileManager.default.fileExists(atPath: target.path)
            if process.terminationReason == .uncaughtSignal && !presentAfterKill { killedMidMove = true }
            let hiddenAfterKill = ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []).filter { $0.contains("importing") }.count
            print("MOVE \(round): \(process.terminationReason == .uncaughtSignal ? "killed" : "finished") at \(delay / 1000) ms; real library present: \(presentAfterKill); hidden leftovers: \(hiddenAfterKill)")
            if presentAfterKill {
                // Only a finished, verified move is ever renamed into place.
                if (try? LibraryLayout.matches(original: original, root: target)) != true { neverHalfBuilt = false }
            } else {
                if (try? LibraryLayout.importLibrary(original, into: target)) == nil || (try? LibraryLayout.matches(original: original, root: target)) != true { retryFinishes = false }
            }
            let hidden = ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []).filter { $0.contains("importing") }
            if !hidden.isEmpty { leftoversCleared = false }
        }
        check(killedMidMove, "the one-time move was killed while it was still running")
        check(neverHalfBuilt, "a killed move never leaves a half-built library under the real name")
        check(retryFinishes, "after a killed move, the next attempt finishes and matches the original exactly")
        check(leftoversCleared, "the next attempt clears the leftovers of the killed move")

        check(sawWork, "the writer was killed while it was actively saving")
        check(allClean, "the library reopens cleanly after every kill")
        check(allSurvived, "every save reported as finished survives the kill")
        check(noneHalfSaved, "no message is half-saved: each has its full attachment, in order")
        check(searchInStep, "search matches the saved messages after every kill")
        print(failures == 0 ? "PASS: LibraryCrashTests all checks" : "FAIL: \(failures) checks failed")
        if failures > 0 { exit(1) }
    }
}
