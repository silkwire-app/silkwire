import Foundation

// Blank-chat flight recorder (Nov 14). Pure logic plus wiring checks; no window, no library.
@main struct BlankChatRecorderTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        let a = UUID(), b = UUID(), c = UUID()
        func row(_ y: CGFloat, _ h: CGFloat = 80) -> CGRect { CGRect(x: 0, y: y, width: 600, height: h) }

        // What counts as blank
        check(BlankChatVisibility.of(frames: [:], viewport: 700, messageCount: 0) == .empty, "an empty room is never blank")
        check(BlankChatVisibility.of(frames: [a: row(10)], viewport: 0, messageCount: 3) == .unmeasured, "an unmeasured view is not called blank")
        check(BlankChatVisibility.of(frames: [a: row(10), b: row(100)], viewport: 700, messageCount: 2) == .showing(2), "rows on screen are counted")
        check(BlankChatVisibility.of(frames: [a: row(-90), b: row(650)], viewport: 700, messageCount: 2) == .showing(1), "a row partly on screen counts")
        check(BlankChatVisibility.of(frames: [a: row(-500), b: row(-200)], viewport: 700, messageCount: 40) == .blank(drawn: 2), "rows all above the view: blank")
        check(BlankChatVisibility.of(frames: [a: row(900), b: row(1200)], viewport: 700, messageCount: 40) == .blank(drawn: 2), "rows all below the view: blank")
        check(BlankChatVisibility.of(frames: [:], viewport: 700, messageCount: 40) == .blank(drawn: 0), "messages exist but no rows drawn: blank")
        check(BlankChatVisibility.of(frames: [a: row(100, 0)], viewport: 700, messageCount: 1) == .blank(drawn: 1), "a zero-height row doesn't count as shown")
        check(BlankChatVisibility.blank(drawn: 3).isBlank && !BlankChatVisibility.showing(1).isBlank, "isBlank")

        // Blank spells
        var watch = BlankChatWatch()
        let t0 = Date(timeIntervalSince1970: 1_000)
        check(watch.update(.showing(3), now: t0) == .none, "showing from the start: nothing to report")
        check(watch.update(.blank(drawn: 0), now: t0) == .wentBlank(epoch: 1), "going blank starts spell 1")
        check(watch.update(.blank(drawn: 2), now: t0.addingTimeInterval(0.2)) == .none, "staying blank is one spell")
        check(watch.stillBlank(epoch: 1), "spell 1 still current while blank")
        check(watch.update(.unmeasured, now: t0.addingTimeInterval(0.3)) == .none && watch.stillBlank(epoch: 1), "an unmeasured frame neither ends nor restarts it")
        check(watch.update(.showing(1), now: t0.addingTimeInterval(1.5)) == .recovered(after: 1.5), "rows back on screen end the spell with its length")
        check(!watch.stillBlank(epoch: 1), "an ended spell is no longer current")
        check(watch.update(.blank(drawn: 0), now: t0.addingTimeInterval(2)) == .wentBlank(epoch: 2), "a new blank is a new spell")
        check(!watch.stillBlank(epoch: 1) && watch.stillBlank(epoch: 2), "an old spell's pending snapshot stands down")
        check(watch.update(.empty, now: t0.addingTimeInterval(3)) == .recovered(after: 1), "a room emptied (archived) ends the spell")
        // Eve's review: leaving a room cancels its pending capture, even if it comes back blank
        var leaving = BlankChatWatch()
        guard case .wentBlank(let pending) = leaving.update(.blank(drawn: 0), now: t0) else { check(false, "leaving setup"); exit(1) }
        leaving.retire()
        check(!leaving.stillBlank(epoch: pending), "a room leaving the screen cancels its pending capture")
        let again = leaving.update(.blank(drawn: 0), now: t0.addingTimeInterval(1))
        check(again != .wentBlank(epoch: pending) && !leaving.stillBlank(epoch: pending), "coming back blank is a new spell; the old capture never fires for it")
        // Eve's review: success only when the file is really saved
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BlankChatRecorderTests-" + UUID().uuidString)
        check(BlankChatReport.write("snapshot", named: "blank-x-marked.txt", in: folder), "a writable folder reports saved")
        check(FileManager.default.fileExists(atPath: folder.appendingPathComponent("blank-x-marked.txt").path), "the snapshot is on disk")
        let blocker = folder.appendingPathComponent("not-a-folder")
        try? Data("x".utf8).write(to: blocker)
        check(!BlankChatReport.write("snapshot", named: "blank-y-marked.txt", in: blocker), "an unwritable place reports not saved")
        try? FileManager.default.removeItem(at: folder)

        // The ring keeps only the newest events, in order
        var ring = BlankChatRing(capacity: 3)
        for i in 0..<5 { ring.append(BlankChatEvent(time: t0.addingTimeInterval(Double(i)), room: a, kind: "k\(i)", detail: "")) }
        check(ring.ordered.map(\.kind) == ["k2", "k3", "k4"], "ring keeps the newest three, oldest first")
        check(ring.items.count == 3, "ring never grows past its capacity")
        var small = BlankChatRing(capacity: 4)
        small.append(BlankChatEvent(time: t0, room: nil, kind: "only", detail: ""))
        check(small.ordered.map(\.kind) == ["only"], "a part-full ring reads in order")

        // Snapshot text: ids and numbers, never message text
        let events = (0..<600).map { BlankChatEvent(time: t0.addingTimeInterval(Double($0) / 10), room: $0 % 2 == 0 ? a : nil, kind: "rows", detail: "n=\($0)") }
        let text = BlankChatReport.render(reason: "marked by Jason", now: t0, build: "abc123", rooms: [(b, "showing 4 top=1234")], events: events)
        check(text.contains("reason: marked by Jason") && text.contains("build: abc123"), "snapshot names its reason and build")
        check(text.contains(BlankChatReport.short(b) + " showing 4"), "snapshot lists each room's state")
        check(text.contains("rows n=599") && !text.contains("rows n=99\n"), "snapshot keeps the newest 500 events")
        check(text.components(separatedBy: "\n").filter { $0.hasPrefix("  ") && $0.contains(" rows ") }.count == BlankChatReport.eventsPerSnapshot, "exactly 500 event lines")
        check(BlankChatReport.short(c).count == 8 && BlankChatReport.short(nil) == "-", "ids are shortened")
        check(BlankChatReport.fileName(now: t0, reason: "marked by Jason").hasSuffix("-marked.txt") && BlankChatReport.fileName(now: t0, reason: "auto: x").hasSuffix("-auto.txt"), "file names say marked or auto")

        // Bounded on disk
        let names = (0..<45).map { String(format: "blank-20261114-1200%02d-000-auto.txt", $0) } + ["notes.md", "other.txt"]
        let gone = BlankChatReport.pruned(names)
        check(gone.count == 5 && gone.first == "blank-20261114-120000-000-auto.txt" && !gone.contains("notes.md") && !gone.contains("other.txt"), "only the oldest of our own snapshots are removed, keeping 40")
        check(BlankChatReport.pruned(Array(names.prefix(10))).isEmpty, "under the limit nothing is removed")
        check(BlankChatReport.dueForAuto(last: nil, now: t0) && !BlankChatReport.dueForAuto(last: t0, now: t0.addingTimeInterval(5)) && BlankChatReport.dueForAuto(last: t0, now: t0.addingTimeInterval(21)), "automatic snapshots at most every 20s per room")

        // Off unless Staging configured it
        BlankChatRecorder.configure(staging: false, library: FileManager.default.temporaryDirectory)
        check(!BlankChatRecorder.enabled && BlankChatRecorder.folder == nil, "the working app never records")

        // Wiring: hooks are in the transcript, and the recorder never moves the view
        let app = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        let recorder = (try? String(contentsOfFile: "Sources/Silkwire/BlankChatRecorder.swift", encoding: .utf8)) ?? ""
        check(!app.isEmpty && !recorder.isEmpty, "sources found for the wiring checks")
        for hook in ["BlankChatRecorder.observeRows(room: conversation.id", "\"user-scroll\"", "\"edge-flip\"", "\"edge-restore\"", "\"question-jump\"", "\"jump-step\"", "\"messages\"", "\"follow-bottom\"", "\"back-to-recent\"", "\"viewport-height\"", "\"resize\"", "\"room-appeared\"", "BlankChatRecorder.configure(staging: store.environment.staging"] {
            check(app.contains(hook), "transcript records " + hook)
        }
        check(app.contains("Button(\"Mark Blank Chat\") { BlankChatRecorder.mark() }.keyboardShortcut(\"b\", modifiers: [.option, .command])"), "Help > Mark Blank Chat, Option-Command-B")
        check(app.contains(".modifier(BlankChatRoomLifecycle(room: conversation.id") && recorder.contains(".onDisappear { BlankChatRecorder.roomGone(room) }") && recorder.contains("BlankChatRecorder.roomGone(old)"), "closing or switching a room stands its capture down")
        check(recorder.contains("if saved { NSSound(named: \"Tink\")?.play() } else { NSSound.beep() }"), "the tink plays only after a confirmed save")
        check(!recorder.contains("save(reason: \"marked by Jason\")\n        NSSound"), "no sound before the save finishes")
        check(!recorder.contains("scrollTo") && !recorder.contains("proxy"), "the recorder never scrolls")
        check(!recorder.contains(".text"), "the recorder never reads message text")

        print(failures == 0 ? "PASS: BlankChatRecorderTests \(checks) checks" : "FAIL: \(failures) of \(checks) checks")
        exit(failures == 0 ? 0 : 1)
    }
}
