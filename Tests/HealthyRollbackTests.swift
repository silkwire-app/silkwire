import AppKit
import Foundation

// Roll Back with a healthy library: Jason sees which messages would leave the app, confirms, and
// goes back. The newer library is kept whole. If the library changes after he looked, he's asked
// again. Synthetic signed bundles and a synthetic SQLite library in a throwaway folder; no
// installer default path is ever used.
@main struct HealthyRollbackTests {
    static let files = FileManager.default
    static func bundle(_ app: URL, revision: Character) throws -> StagingInstaller.Identity {
        try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try files.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Contents/MacOS/Silkwire").path)
        let info: [String: Any] = ["CFBundleExecutable": "Silkwire", "CFBundleIdentifier": "app.silkwire.staging", "CFBundlePackageType": "APPL", "SilkwireEnvironment": "staging", "SilkwireGitRevision": String(repeating: revision, count: 40)]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/codesign"); job.arguments = ["--force", "--sign", "-", "--timestamp=none", app.path]
        job.standardError = FileHandle.nullDevice; try job.run(); job.waitUntilExit()
        guard job.terminationStatus == 0 else { throw nativeFailure("Fixture signing failed") }
        return try StagingInstaller.identify(app)
    }

    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL " + label) } }
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("healthy-rollback-" + UUID().uuidString.prefix(8))
        let installer = StagingInstaller(applications: root.appendingPathComponent("Applications"), library: root.appendingPathComponent("Library"), processPaths: { [] })
        let library = installer.library, sqlite = library.appendingPathComponent("SQLite Library")
        let media = FolderMedia(directory: sqlite.appendingPathComponent("Media"))
        func database() throws -> LibraryDatabase {
            try files.createDirectory(at: sqlite, withIntermediateDirectories: true)
            return try LibraryDatabase(url: sqlite.appendingPathComponent("Library.sqlite"))
        }
        func say(_ id: String, _ text: String, author: String = "Jason", minutes: Double = 0) throws {
            let sequence = ((try database().rows("SELECT count(*) FROM messages").first?.first) as? Int) ?? 0
            try database().saveMessage(["id": id, "author": author, "text": text, "state": "sent", "createdAt": 818_000_000 + minutes * 60], conversationID: "room", seq: sequence, media: media)
        }
        func draft(_ text: String) throws { try database().saveConversation(["id": "room", "projectID": "project", "title": "Synthetic room", "draft": text], position: 0, media: media) }
        func texts(_ folder: URL) throws -> [String] {
            let copy = root.appendingPathComponent("read-" + UUID().uuidString); try files.copyItem(at: folder.appendingPathComponent("SQLite Library"), to: copy)
            return try LibraryDatabase(url: copy.appendingPathComponent("Library.sqlite")).rows("SELECT text FROM messages ORDER BY seq").compactMap { $0.first as? String }
        }
        func draftText(_ folder: URL) throws -> String? {
            let copy = root.appendingPathComponent("read-" + UUID().uuidString); try files.copyItem(at: folder.appendingPathComponent("SQLite Library"), to: copy)
            let body = try LibraryDatabase(url: copy.appendingPathComponent("Library.sqlite")).rows("SELECT body FROM conversations WHERE id = 'room'").first?.first as? String
            return (try LibraryDatabase.object(body ?? "{}") as? [String: Any])?["draft"] as? String
        }

        // The older build and its library, then the newer build.
        let oldApp = root.appendingPathComponent("old.app"), newApp = root.appendingPathComponent("new.app")
        let old = try bundle(oldApp, revision: "a"), new = try bundle(newApp, revision: "b")
        try draft("OLD DRAFT, never sent"); try say("m1", "OLD MESSAGE")
        try files.createDirectory(at: library.appendingPathComponent("Diagnostics"), withIntermediateDirectories: true)
        _ = try installer.install(candidate: oldApp, reviewed: old)
        let receipt = try installer.install(candidate: newApp, reviewed: new)
        let backup = StagingInstaller.Backup(path: URL(fileURLWithPath: receipt["backup"] as! String), identity: old, savedAt: nil)
        let snapshot = try StagingInstaller.manifest(backup.path.deletingLastPathComponent().appendingPathComponent("Library"))
        func unchanged(_ before: [String: String]) -> Bool {
            (try? StagingInstaller.manifest(library)) == before && installer.installed()?.manifestSHA256 == new.manifestSHA256 && !installer.hasInterruptedOperation
        }
        func code(_ body: () throws -> Void) -> (Int, String) { do { try body(); return (0, "") } catch { return ((error as NSError).code, error.localizedDescription) } }

        // MARK: 1. What he sees.
        let nothingNew = try installer.reviewLibraryRecovery(backup: backup)
        check(!nothingNew.damaged && nothingNew.leaving.isEmpty && nothingNew.summary.contains("No messages or drafts would leave"), "1: a healthy library with nothing newer can be reviewed, and says nothing would leave")
        try say("m2", "NEWER MESSAGE", minutes: 5); try say("m3", "NEWEST REPLY", author: "Claude", minutes: 6); try draft("NEWER DRAFT")
        let before = try StagingInstaller.manifest(library)
        let review = try installer.reviewLibraryRecovery(backup: backup)
        check(!review.damaged && review.leaving.map(\.text) == ["NEWEST REPLY", "NEWER MESSAGE", "NEWER DRAFT"], "1: it lists exactly the messages that would leave, newest first, then the draft: \(review.leaving.map(\.text))")
        check(review.leaving.first?.author == "Claude" && review.leaving.first?.room == "Synthetic room" && review.leaving.first?.date != nil && !review.list.contains("OLD MESSAGE"), "1: with who, where and when; the older message stays off the list")
        check(review.summary.contains("healthy") && review.summary.contains("2 messages and 1 unsent draft") && review.summary.contains("Later Library") && review.summary.contains("never deleted"), "1: the summary counts them and says the newer library is kept: \(review.summary)")
        check(unchanged(before), "1: looking changes nothing")
        let alert = RollbackReviewAlert.make(review, version: "Dec 8", again: false)
        let shown = ((alert.accessoryView as? NSScrollView)?.documentView as? NSTextView)?.string ?? ""
        check(alert.messageText == "Go back to Dec 8?" && shown.contains("NEWER MESSAGE") && shown.contains("NEWEST REPLY") && shown.contains("NEWER DRAFT"), "1: the real question shows every one of them")
        check(alert.buttons.map(\.title) == [RollbackReviewAlert.keep, RollbackReviewAlert.goBack] && alert.buttons[0].keyEquivalent == "\r", "1: keeping the current library is the default button")

        // MARK: 2. Nothing happens without his confirmation.
        let refused = code { _ = try installer.recover(backup: backup, reviewed: old) }
        check(refused.1.contains("needs your review") && unchanged(before), "2: without a review, Roll Back refuses and changes nothing: \(refused.1)")

        // MARK: 3. The library changes after he looked.
        try Data("a log line\n".utf8).write(to: library.appendingPathComponent("Diagnostics/connections.log"))
        check(try installer.reviewLibraryRecovery(backup: backup).fingerprint == review.fingerprint, "3: Silkwire's own log is not a change to what he reviewed")
        _ = try database().rows("PRAGMA wal_checkpoint(TRUNCATE)")
        check(try installer.reviewLibraryRecovery(backup: backup).fingerprint == review.fingerprint, "3: nor is the database tidying its own files as the app closes")
        try say("m4", "SENT AFTER HE LOOKED", minutes: 7)
        let changed = try StagingInstaller.manifest(library)
        let again = code { _ = try installer.recover(backup: backup, reviewed: old, libraryApproval: review.fingerprint) }
        check(again.0 == StagingInstaller.reviewAgainCode && again.1.contains("Review it again") && unchanged(changed), "3: a later message voids the approval; nothing is restored: \(again.1)")
        var asked: [StagingInstaller.LibraryRecoveryReview] = []
        let kept = code { _ = try installer.recover(backup: backup, reviewed: old, libraryApproval: review.fingerprint, askAgain: { asked.append($0); return false }) }
        check(asked.count == 1 && asked[0].leaving.first?.text == "SENT AFTER HE LOOKED" && kept.1.contains("You kept the current library") && unchanged(changed), "3: he's asked again with the new list, and Keep changes nothing")
        check(RollbackReviewAlert.make(asked[0], version: "Dec 8", again: true).messageText.contains("changed since you looked"), "3: the second question says why it's back")
        try draft("DRAFT AFTER HE LOOKED")
        asked = []
        let latest = try StagingInstaller.manifest(library)
        let rolled = try installer.recover(backup: backup, reviewed: old, libraryApproval: review.fingerprint, askAgain: { review in
            asked.append(review)
            if asked.count == 1 { try? say("m5", "ARRIVED WHILE HE WAS ANSWERING", minutes: 8) }
            return true
        })
        check(asked.count == 2 && asked[0].leaving.contains { $0.text == "DRAFT AFTER HE LOOKED" } && asked[1].leaving.first?.text == "ARRIVED WHILE HE WAS ANSWERING", "3: a change while he was answering asks once more, so he always confirmed exactly what leaves")

        // MARK: 4. He goes back.
        check(installer.installed()?.manifestSHA256 == old.manifestSHA256 && !installer.hasInterruptedOperation, "4: the older app is in place")
        check(try StagingInstaller.manifest(library) == snapshot, "4: with its matched library, byte for byte")
        check(try texts(library) == ["OLD MESSAGE"] && draftText(library) == "OLD DRAFT, never sent", "4: the old message and the old draft are there")
        let later = URL(fileURLWithPath: rolled["laterLibraryRetained"] as? String ?? "/nonexistent")
        check(later.lastPathComponent == "Later Library" && later.path.hasPrefix(installer.backups.path + "/"), "4: the newer library is in Later Library")
        check(try texts(later) == ["OLD MESSAGE", "NEWER MESSAGE", "NEWEST REPLY", "SENT AFTER HE LOOKED", "ARRIVED WHILE HE WAS ANSWERING"] && draftText(later) == "DRAFT AFTER HE LOOKED" && latest.count > 0, "4: whole, with every newer message and the newer draft")
        let laterBytes = try StagingInstaller.manifest(later)

        // MARK: 5. It stays there.
        _ = try installer.install(candidate: newApp, reviewed: new)
        try say("n1", "SECOND ROUND", minutes: 20)
        let second = try installer.recover(backup: backup, reviewed: old, libraryApproval: installer.reviewLibraryRecovery(backup: backup).fingerprint)
        let secondLater = URL(fileURLWithPath: second["laterLibraryRetained"] as? String ?? "/nonexistent")
        check(secondLater != later && (try? StagingInstaller.manifest(later)) == laterBytes && (try? texts(secondLater)) == ["OLD MESSAGE", "SECOND ROUND"], "5: installing again and going back again leaves the first Later Library untouched, beside the second")

        // MARK: 6. A damaged library still goes through the same question.
        _ = try installer.install(candidate: newApp, reviewed: new)
        try database().saveMessage(["id": "p1", "author": "Jason", "text": "WITH A FILE", "state": "sent", "createdAt": 818_009_000.0, "attachments": [["name": "a.txt", "data": Data("synthetic".utf8).base64EncodedString()]]], conversationID: "room", seq: 9, media: media)
        try files.removeItem(at: sqlite.appendingPathComponent("Media"))
        let damaged = try installer.reviewLibraryRecovery(backup: backup)
        check(damaged.damaged && damaged.summary.contains("damaged") && damaged.leaving.map(\.text) == ["WITH A FILE"], "6: a damaged library says so and lists what would leave")
        _ = try installer.recover(backup: backup, reviewed: old, libraryApproval: damaged.fingerprint)
        check(try StagingInstaller.manifest(library) == snapshot, "6: and can still be restored")

        print("\(checks - failures)/\(checks) healthy-rollback checks passed")
        if failures > 0 { exit(1) }
    }
}
