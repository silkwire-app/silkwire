import Foundation

// Restart acceptance for the SQLite library (step 3b persister), across real processes.
//
// The test process never opens the library itself. It launches fresh copies of this same
// executable, one per stage, so every reload sees only what an earlier process left on disk:
//   1. save          a new synthetic library: drafts, attachment bytes, room order, settings
//                    and a stopping job card with a physical hold. Saved; the process exits
//                    without closing the database.
//   2. edit          a NEW process reloads and checks those exact values, then edits the
//                    draft, removes one attachment and records the job acknowledgement. Saved.
//   3. verify-final  a NEW process checks the edits survived and that the other rooms are
//                    byte-for-byte what the first process wrote.
// Every child's exit is checked: a child that cannot be launched, is killed, times out,
// exits non-zero or exits without finishing its stage fails the test. Two deliberate
// wrong-value runs must FAIL (a library copy taken before the stage-2 save, and stage-1
// expectations against the final library), showing the checks catch lost state.
@main struct SQLiteRestartAcceptanceTests {
    static let roleKey = "SILKWIRE_RESTART_ROLE", libraryKey = "SILKWIRE_RESTART_LIBRARY", evidenceKey = "SILKWIRE_RESTART_EVIDENCE"
    static let prefix = "SQLiteRestartAcceptanceTests-"
    static var failures = 0, passes = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { passes += 1; print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    static func checkEqual<T: Equatable>(_ found: T, _ expected: T, _ name: String) {
        check(found == expected, found == expected ? name : "\(name) (expected \(expected), found \(found))")
    }
    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e }()
    static func encoded<T: Encodable>(_ value: T) -> Data? { try? encoder.encode(value) }

    // MARK: Synthetic fixture (fixed IDs and dates, so every process builds the same values)

    static func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "5EED0000-0000-4000-8000-%012X", n))! }
    static func short(_ id: UUID) -> String { String(id.uuidString.suffix(4)) }
    static let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    /// Every byte value appears, so a text-only or truncating path cannot pass.
    static func bytes(_ seed: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ seed) }) }
    static let alphaID = id(10), bravoID = id(11), charlieID = id(12)
    static let capturesID = id(31), shotID = id(40), jobID = id(50)
    static let draftV1 = "Alpha draft v1 · unsent ✓\nsecond line", draftV2 = "Alpha draft v2 · edited after restart"

    static func message(_ n: Int, _ author: String, _ text: String, _ attachments: [Attachment]? = nil) -> Message {
        var m = Message(author: author, text: text, state: "completed")
        m.id = id(n); m.createdAt = t0.addingTimeInterval(Double(n)); m.attachments = attachments
        return m
    }
    static func room(_ roomID: UUID, _ title: String, project: UUID) -> Conversation {
        var c = Conversation(); c.id = roomID; c.projectID = project; c.title = title; c.createdAt = t0; c.updatedAt = t0
        return c
    }

    /// Stage 1: what the first process saves.
    static func savedWorkspace() -> ConversationWorkspace {
        var project = Project(); project.id = id(1); project.name = "Restart fixture"; project.participants = ["eve", "claude", "codex"]

        var alpha = room(alphaID, "Alpha", project: project.id)
        alpha.draft = draftV1
        alpha.recipient = "claude"
        alpha.draftAttachments = [Attachment(id: id(20), name: "draft-notes.bin", mimeType: "application/octet-stream", data: bytes(1, 1500))]
        alpha.teamSettings = ["claude": RoomTeammateSetting(model: "fixture-model-a", effort: "high", speed: nil),
                              "codex": RoomTeammateSetting(model: nil, effort: "low", speed: "fast")]
        alpha.messages = [
            message(30, "Jason", "Please run the build and test checks."),
            message(31, "Claude", "Captures from the run.", [Attachment(id: shotID, name: "shot.png", mimeType: "image/png", data: bytes(3, 6000)),
                                                             Attachment(id: id(41), name: "trace.log", mimeType: "text/plain", data: bytes(9, 3000))]),
            message(32, "Claude", BackgroundJobText.acknowledgement("Run build and test checks")),
        ]
        var job = BackgroundJobCard(id: jobID, agent: "claude", title: "Run build and test checks", originRequestID: "restart-request-1",
                                    work: #"{"action":"run","checks":[{"name":"build"},{"name":"test"}]}"#, workspaceID: id(51))
        job.phase = .stopping; job.revision = 7; job.progress = "Step 3 of 4: test"
        job.submittedAt = t0; job.startedAt = t0.addingTimeInterval(5)
        job.stopRequested = true; job.stopRecorded = true; job.operationID = id(52)
        job.physicalChecked = true; job.physicalHold = "Step 3 (test) may still hold the work slot."
        job.resultID = id(53); job.completionID = id(54); job.resultAcknowledged = false
        alpha.backgroundJobs = [job]

        var bravo = room(bravoID, "Bravo", project: project.id)
        bravo.draft = "Bravo draft must not change"
        bravo.draftAttachments = [Attachment(id: id(21), name: "bravo-draft.bin", mimeType: "application/octet-stream", data: bytes(5, 1200))]
        bravo.teamSettings = ["eve": RoomTeammateSetting(model: "fixture-model-b", effort: nil, speed: nil)]
        bravo.messages = [message(33, "Jason", "Bravo question", [Attachment(id: id(42), name: "bravo.png", mimeType: "image/png", data: bytes(11, 5000))]),
                          message(34, "Codex", "Bravo answer")]
        // An unacknowledged card in the other room: an acknowledgement filed in the wrong room shows up here.
        var done = BackgroundJobCard(id: id(55), agent: "codex", title: "Run test check", originRequestID: "restart-request-2", work: #"{"action":"run"}"#, workspaceID: id(51))
        done.phase = .completed; done.submittedAt = t0; done.startedAt = t0; done.endedAt = t0.addingTimeInterval(30)
        done.physicalChecked = true; done.resultID = id(56); done.resultAcknowledged = false
        bravo.backgroundJobs = [done]

        var charlie = room(charlieID, "Charlie", project: project.id)
        charlie.messages = [message(35, "Eve", "Charlie stays as it was.")]

        // Every workspace setting flipped from its default.
        var preferences = WorkspacePreferences()
        preferences.completionChime = false; preferences.sidebarVisible = false; preferences.reduceMotion = true
        preferences.autoScrollReplies = false; preferences.textCompletion = false; preferences.automaticCorrection = true
        preferences.startRepliesAtPrompt = false; preferences.openFloor = true; preferences.chimeIn = false; preferences.readFirst = false
        // Room order deliberately differs from creation and ID order.
        return ConversationWorkspace(activeID: alphaID, conversations: [charlie, alpha, bravo], projects: [project], preferences: preferences)
    }

    /// Stage 2: the edits, applied to whatever the second process loaded.
    static func applyEdits(_ w: inout ConversationWorkspace) -> Bool {
        guard let a = w.conversations.firstIndex(where: { $0.id == alphaID }),
              let m = w.conversations[a].messages.firstIndex(where: { $0.id == capturesID }),
              w.conversations[a].messages[m].attachments?.contains(where: { $0.id == shotID }) == true,
              let j = w.conversations[a].backgroundJobs?.firstIndex(where: { $0.id == jobID }) else { return false }
        w.conversations[a].draft = draftV2
        w.conversations[a].messages[m].attachments?.removeAll { $0.id == shotID }
        w.conversations[a].backgroundJobs?[j].resultAcknowledged = true
        return true
    }
    static func editedWorkspace() -> ConversationWorkspace { var w = savedWorkspace(); _ = applyEdits(&w); return w }

    /// Stage 1 saves every message at revision 1 (empty library, store revision 1). After the
    /// restart the base is 1 and the store counter restarts at 1, so only the edited message
    /// is rewritten, at revision 2.
    static let messageIDs = [30, 31, 32, 33, 34, 35].map(id)
    static let savedRevisions = Dictionary(uniqueKeysWithValues: messageIDs.map { ($0, 1) })
    static let finalRevisions = savedRevisions.merging([capturesID: 2]) { _, new in new }

    // MARK: Checks a child runs against the library on disk

    static func rawRoom(_ db: LibraryDatabase, _ room: UUID) throws -> String {
        func line(_ row: [Any?]) -> String { row.map { $0.map { "\($0)" } ?? "NULL" }.joined(separator: " | ") }
        var lines = try db.rows("SELECT position, title, body FROM conversations WHERE id = ?", [room.uuidString]).map { "room " + line($0) }
        lines += try db.rows("SELECT id, seq, revision, author, text, body FROM messages WHERE conversation_id = ? ORDER BY seq", [room.uuidString]).map { "message " + line($0) }
        lines += try db.rows("""
            SELECT a.message_id, a.position, a.sha256, a.byte_count, a.body FROM attachments a JOIN messages m ON m.id = a.message_id
            WHERE m.conversation_id = ? ORDER BY m.seq, a.position
            """, [room.uuidString]).map { "attachment " + line($0) }
        return lines.joined(separator: "\n")
    }
    static func attachmentSummary(_ room: Conversation) -> [String] {
        room.messages.flatMap { m in (m.attachments ?? []).map { "\(short(m.id)) \($0.name) \($0.data.count) \(FolderMedia.digest($0.data).prefix(12))" } }
    }

    static func verify(_ expected: ConversationWorkspace, revisions: [UUID: Int], library: URL, evidence: URL) throws {
        let database = try LibraryDatabase(url: library.appendingPathComponent("Library.sqlite"))
        let media = FolderMedia(directory: library.appendingPathComponent("Media", isDirectory: true))
        checkEqual(try database.rows("PRAGMA integrity_check").first?.first as? String, "ok", "library: integrity check")
        let persister = try SQLiteWorkspacePersister(database: database, media: media)
        guard let loaded = try persister.load() else { check(false, "library: a saved workspace reloads"); return }
        check(encoded(loaded) != nil && encoded(loaded) == encoded(expected), "library: the whole workspace reloads exactly")
        checkEqual(loaded.conversations.map(\.title), expected.conversations.map(\.title), "room order")
        checkEqual(loaded.conversations.map(\.id), expected.conversations.map(\.id), "room order by ID")
        checkEqual(loaded.activeID, expected.activeID, "active room")
        checkEqual(loaded.preferences, expected.preferences, "settings: workspace preferences")
        checkEqual(loaded.projects.map(\.id), expected.projects.map(\.id), "projects")

        for room in expected.conversations {
            let name = room.title
            guard let got = loaded.conversations.first(where: { $0.id == room.id }) else { check(false, "\(name): room is present"); continue }
            checkEqual(got.draft, room.draft, "\(name): draft text")
            checkEqual(got.draftAttachments.map { FolderMedia.digest($0.data) }, room.draftAttachments.map { FolderMedia.digest($0.data) }, "\(name): draft attachment bytes")
            check(got.draftAttachments == room.draftAttachments, "\(name): draft attachments")
            check(got.teamSettings == room.teamSettings, "\(name): room settings")
            checkEqual(got.messages.map { short($0.id) + " " + $0.text }, room.messages.map { short($0.id) + " " + $0.text }, "\(name): messages and their order")
            checkEqual(attachmentSummary(got), attachmentSummary(room), "\(name): message attachments")
            check(got.messages.map(\.attachments) == room.messages.map(\.attachments), "\(name): message attachment bytes")
            check(got.backgroundJobs == room.backgroundJobs, "\(name): job cards")
            check(encoded(got) == encoded(room), "\(name): every room field")
            for want in room.backgroundJobs ?? [] {
                guard let card = got.backgroundJobs?.first(where: { $0.id == want.id }) else { check(false, "\(name): job \(short(want.id)) is present"); continue }
                checkEqual(card.phase, want.phase, "\(name): job phase")
                checkEqual([card.stopRequested, card.stopRecorded], [want.stopRequested, want.stopRecorded], "\(name): job stop recorded")
                checkEqual(card.physicalHold, want.physicalHold, "\(name): job physical hold")
                checkEqual(card.operationID, want.operationID, "\(name): job held operation")
                checkEqual(card.holdsWorkspace, want.holdsWorkspace, "\(name): job holds the workspace")
                checkEqual(card.resultAcknowledged, want.resultAcknowledged, "\(name): job acknowledgement")
            }

            // On disk: revisions, attachment rows, media bytes.
            checkEqual(try room.messages.map { "\(short($0.id)):\(try database.savedRevision(of: $0.id.uuidString) ?? -1)" },
                       room.messages.map { "\(short($0.id)):\(revisions[$0.id] ?? -1)" }, "\(name): message revisions")
            var rows: [String] = [], wanted: [String] = [], mediaIntact = true
            for m in room.messages {
                rows += try database.rows("SELECT sha256, byte_count FROM attachments WHERE message_id = ? ORDER BY position", [m.id.uuidString])
                    .map { "\(short(m.id)) \($0[0] as? String ?? "?") \($0[1] as? Int ?? -1)" }
                for a in m.attachments ?? [] {
                    wanted.append("\(short(m.id)) \(FolderMedia.digest(a.data)) \(a.data.count)")
                    if (try? media.load(FolderMedia.digest(a.data))) != a.data { mediaIntact = false }
                }
            }
            checkEqual(rows, wanted, "\(name): attachment rows")
            check(mediaIntact, "\(name): attachment bytes in the media store")

            // Rooms the edit must not touch: their rows are exactly what the first process wrote.
            let snapshot = evidence.appendingPathComponent(room.id.uuidString + ".txt")
            if let before = try? String(contentsOf: snapshot, encoding: .utf8) {
                check(try rawRoom(database, room.id) == before, "\(name): rows on disk unchanged since the first process")
            }
        }
        let shot = FolderMedia.digest(bytes(3, 6000))
        let shotRows = try database.rows("SELECT COUNT(*) FROM attachments WHERE sha256 = ?", [shot]).first?.first as? Int ?? -1
        let expectedShot = expected.conversations.flatMap(\.messages).flatMap { $0.attachments ?? [] }.filter { $0.id == shotID }.count
        checkEqual(shotRows, expectedShot, "Alpha: shot.png attachment rows")
        print("INFO: shot.png bytes still in the media store: \(FileManager.default.fileExists(atPath: media.url(for: shot).path)) (content-addressed media is not collected)")
    }

    // MARK: Child stages

    static func saveStage(_ library: URL, _ evidence: URL) throws {
        let dbURL = library.appendingPathComponent("Library.sqlite")
        check(!FileManager.default.fileExists(atPath: dbURL.path), "save: starts from an empty synthetic library")
        let persister = try SQLiteWorkspacePersister(database: LibraryDatabase(url: dbURL), media: FolderMedia(directory: library.appendingPathComponent("Media", isDirectory: true)))
        check(try persister.load() == nil, "save: nothing to load before the first save")
        try persister.persist(savedWorkspace(), revision: 1)
        check(persister.refusedMessageIDs.isEmpty, "save: nothing refused")
        for room in [bravoID, charlieID] {
            try rawRoom(persister.database, room).write(to: evidence.appendingPathComponent(room.uuidString + ".txt"), atomically: true, encoding: .utf8)
        }
        // The process exits with the database still open (no close, no checkpoint).
        withExtendedLifetime(persister) { finish("save") }
    }

    static func editStage(_ library: URL, _ evidence: URL) throws {
        try verify(savedWorkspace(), revisions: savedRevisions, library: library, evidence: evidence)
        guard failures == 0 else { print("FAIL: edit: the saved state did not reload exactly; nothing edited"); return }
        let persister = try SQLiteWorkspacePersister(database: LibraryDatabase(url: library.appendingPathComponent("Library.sqlite")),
                                                     media: FolderMedia(directory: library.appendingPathComponent("Media", isDirectory: true)))
        guard var workspace = try persister.load() else { check(false, "edit: the library loads"); return }
        check(applyEdits(&workspace), "edit: found the draft, the attachment and the job card to change")
        check(encoded(workspace) == encoded(editedWorkspace()), "edit: the edited workspace is exactly the expected next state")
        // The store's snapshot counter restarts at 1 every launch.
        try persister.persist(workspace, revision: 1)
        check(persister.refusedMessageIDs.isEmpty, "edit: nothing refused after the restart")
        withExtendedLifetime(persister) { finish("edit") }
    }

    static func finish(_ role: String) -> Never {
        print("CHILD-DONE \(role) pid=\(getpid()) passes=\(passes) failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    static func child(_ role: String) -> Never {
        print("CHILD-START \(role) pid=\(getpid())")
        switch role {   // Roles that only exercise the launcher's failure detection.
        case "exit-nonzero": exit(3)
        case "exit-silently": exit(0)
        case "killed": kill(getpid(), SIGKILL); exit(0)
        default: break
        }
        let environment = ProcessInfo.processInfo.environment
        guard let libraryPath = environment[libraryKey], let evidencePath = environment[evidenceKey] else { print("FAIL: no synthetic library given"); exit(2) }
        let library = URL(fileURLWithPath: libraryPath).standardizedFileURL, evidence = URL(fileURLWithPath: evidencePath).standardizedFileURL
        // Synthetic storage only: refuse anything outside this suite's temporary folder.
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.path + "/"
        guard library.path.hasPrefix(temporary), library.path.contains("/" + prefix), evidence.path.hasPrefix(temporary) else {
            print("FAIL: refusing a library outside this suite's temporary storage: \(library.path)"); exit(2)
        }
        do {
            switch role {
            case "save": try saveStage(library, evidence)
            case "edit": try editStage(library, evidence)
            case "verify-final": try verify(editedWorkspace(), revisions: finalRevisions, library: library, evidence: evidence)
            case "verify-saved": try verify(savedWorkspace(), revisions: savedRevisions, library: library, evidence: evidence)
            default: print("FAIL: unknown role \(role)"); exit(2)
            }
        } catch { check(false, "\(role): \(error)") }
        finish(role)
    }

    // MARK: Launcher (posix_spawn + waitpid: exact exit code or signal, launch errors, deadline)

    struct Child {
        var role = "", launched = false, pid: pid_t = 0, exitCode: Int32? = nil, signal: Int32? = nil, timedOut = false, spawnError: Int32 = 0, output = ""
        var summary: String {
            if !launched { return "not launched: " + String(cString: strerror(spawnError)) }
            if timedOut { return "pid \(pid) timed out and was killed" }
            if let signal { return "pid \(pid) killed by signal \(signal)" }
            return "pid \(pid) exit \(exitCode.map(String.init) ?? "unknown")"
        }
        /// The child's own last line: it ran its whole stage, in this process.
        func finished(failuresZero: Bool) -> Bool {
            guard let done = output.split(separator: "\n").last(where: { $0.hasPrefix("CHILD-DONE ") }) else { return false }
            return done.hasPrefix("CHILD-DONE \(role) pid=\(pid) ") && done.hasSuffix(" failures=0") == failuresZero
        }
        /// The only outcome a stage accepts.
        var accepted: Bool { launched && !timedOut && signal == nil && exitCode == 0 && finished(failuresZero: true) }
        /// A deliberate wrong-value run: it must run to the end and fail its checks.
        var failedItsChecks: Bool { launched && !timedOut && signal == nil && exitCode == 1 && finished(failuresZero: false) }
    }

    static func launch(_ executable: String, role: String, library: URL?, evidence: URL?, log: URL, deadline: TimeInterval = 120) -> Child {
        var result = Child(); result.role = role
        var environment = ProcessInfo.processInfo.environment
        environment[roleKey] = role
        environment[libraryKey] = library?.path; environment[evidenceKey] = evidence?.path
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable), nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        var pid: pid_t = 0
        let code = posix_spawn(&pid, executable, &actions, nil, argv, envp)
        guard code == 0 else { result.spawnError = code; return result }
        result.launched = true; result.pid = pid
        var status: Int32 = 0
        let end = Date().addingTimeInterval(deadline)
        while true {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { break }
            if waited == -1 && errno != EINTR { result.timedOut = true; break }
            if Date() > end { kill(pid, SIGKILL); _ = waitpid(pid, &status, 0); result.timedOut = true; break }
            usleep(20_000)
        }
        if !result.timedOut {
            let low = status & 0x7f
            if low == 0 { result.exitCode = (status >> 8) & 0xff } else if low != 0x7f { result.signal = low }
        }
        result.output = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return result
    }

    // MARK: Test process

    static func main() throws {
        setbuf(stdout, nil)
        if let role = ProcessInfo.processInfo.environment[roleKey] { child(role) }

        let files = FileManager.default
        guard let executable = Bundle.main.executableURL?.path, files.isExecutableFile(atPath: executable) else { print("FAIL: cannot find the test executable"); exit(1) }
        let base = files.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        let library = base.appendingPathComponent("library", isDirectory: true), lost = base.appendingPathComponent("lost-edit-copy", isDirectory: true)
        let evidence = base.appendingPathComponent("evidence", isDirectory: true), logs = base.appendingPathComponent("logs", isDirectory: true)
        for folder in [library, evidence, logs] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        print("Synthetic library: \(library.path)")
        var count = 0, pids: Set<pid_t> = [getpid()]
        func run(_ role: String, _ target: URL?, path: String = executable, label: String? = nil) -> Child {
            count += 1
            let child = launch(path, role: role, library: target, evidence: target == nil ? nil : evidence, log: logs.appendingPathComponent("\(count)-\(role).log"))
            let tag = label ?? role
            print("--- child \(count) [\(tag)] \(child.summary)")
            for line in child.output.split(separator: "\n", omittingEmptySubsequences: false) where !line.isEmpty { print("    [\(tag)] \(line)") }
            return child
        }
        func stage(_ role: String, _ target: URL) -> Bool {
            let child = run(role, target)
            check(child.accepted, "stage \(role): a new process ran the whole stage and exited 0 (\(child.summary))")
            if child.launched { check(!pids.contains(child.pid), "stage \(role): pid \(child.pid) is a process not used before"); pids.insert(child.pid) }
            return child.accepted
        }

        // 0. The launcher: anything but a clean, finished child is a failure.
        let missing = run("save", nil, path: base.appendingPathComponent("no-such-executable").path, label: "launcher check")
        check(!missing.launched && !missing.accepted, "launcher: a child that cannot be launched fails the stage (\(missing.summary))")
        for (role, what) in [("exit-nonzero", "exits non-zero"), ("killed", "is killed by a signal"), ("exit-silently", "exits 0 without finishing its stage")] {
            let child = run(role, nil, label: "launcher check")
            check(child.launched && !child.accepted, "launcher: a child that \(what) fails the stage (\(child.summary))")
        }

        // 1-3. Save, restart and edit, restart and verify.
        if stage("save", library) {
            let listing = (try? files.contentsOfDirectory(atPath: library.path).sorted()) ?? []
            print("INFO: after the first process exited the library folder holds: " + listing.map { name in
                "\(name) (\(((try? files.attributesOfItem(atPath: library.appendingPathComponent(name).path))?[.size] as? Int) ?? 0) bytes)" }.joined(separator: ", "))
            // Taken while no process has the library open: the state an edit that never landed leaves.
            try files.copyItem(at: library, to: lost)
            if stage("edit", library), stage("verify-final", library) {
                // Deliberate wrong values: the final checks must catch a lost edit...
                let lostRun = run("verify-final", lost, label: "expected to fail · final checks on a copy without the edit")
                let caught = ["FAIL: Alpha: draft text", "FAIL: Alpha: message attachments", "FAIL: Alpha: job acknowledgement",
                              "FAIL: Alpha: message revisions", "FAIL: Alpha: shot.png attachment rows"]
                check(lostRun.failedItsChecks && caught.allSatisfy(lostRun.output.contains),
                      "wrong value: a library missing the edit fails the final checks on the draft, the removed attachment, the acknowledgement and the revision (\(lostRun.summary))")
                let untouched = ["PASS: Bravo: every room field", "PASS: Bravo: rows on disk unchanged since the first process",
                                 "PASS: Charlie: every room field", "PASS: Charlie: rows on disk unchanged since the first process", "PASS: room order"]
                check(untouched.allSatisfy(lostRun.output.contains), "wrong value: the same run still passes the rooms and order that really are unchanged")
                // ...and the first stage's expectations must not pass on the edited library.
                let staleRun = run("verify-saved", library, label: "expected to fail · first-stage values on the final library")
                check(staleRun.failedItsChecks && ["FAIL: Alpha: draft text", "FAIL: Alpha: job acknowledgement"].allSatisfy(staleRun.output.contains),
                      "wrong value: the first stage's values fail against the edited library (\(staleRun.summary))")
                // The read-only failing runs changed nothing.
                _ = stage("verify-final", library)
            }
        }

        print("SQLiteRestartAcceptanceTests: \(passes) passed, \(failures) failed")
        if failures == 0 { try? files.removeItem(at: base) } else { print("Fixture kept for inspection: \(base.path)") }
        exit(failures == 0 ? 0 : 1)
    }
}
