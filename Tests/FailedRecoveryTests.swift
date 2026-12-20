import Foundation
import Darwin

// A recovery that fails, or is killed, just after the library is moved to "Later Library": the app
// and the library must both end where they started, and the operation's record must stay until both
// are confirmed there. Synthetic signed bundles and a synthetic SQLite library in a throwaway
// folder; no installer default path is ever used.
@main struct FailedRecoveryTests {
    static let files = FileManager.default
    struct SaveFailed: LocalizedError { var errorDescription: String? { "Synthetic: the record could not be saved." } }

    /// The save right after the library was moved aside, and before anything replaced it.
    static func isJustAfterMove(_ record: StagingInstaller.InterruptedOperation) -> Bool {
        record.action == "rollback" && record.laterLibrary != nil && record.libraryReplacementBegan && record.receipt == nil
    }

    struct Place {
        let root: URL
        let installer: StagingInstaller
        let old: StagingInstaller.Identity, new: StagingInstaller.Identity
        let newApp: URL
        let backup: StagingInstaller.Backup
        var library: URL { installer.library }
        init(root: URL, installer: StagingInstaller, old: StagingInstaller.Identity, new: StagingInstaller.Identity, newApp: URL, backup: StagingInstaller.Backup) {
            self.root = root; self.installer = installer; self.old = old; self.new = new; self.newApp = newApp; self.backup = backup
        }
        func libraryBytes() throws -> [String: String] { try StagingInstaller.manifest(installer.library) }
        func recover(_ hook: @escaping (StagingInstaller.InterruptedOperation) throws -> Void = { _ in }) throws -> [String: Any] {
            var installer = installer; installer.beforeRecordSave = hook
            let review = try installer.reviewLibraryRecovery(backup: backup)
            return try installer.recover(backup: backup, reviewed: old, libraryApproval: review.fingerprint)
        }
        func folders(_ part: String) -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(at: installer.backups, includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.contains(part) }
        }
        func later() -> [URL] { folders("before-recovery").map { $0.appendingPathComponent("Later Library") }.filter { FileManager.default.fileExists(atPath: $0.path) } }
    }

    static func shell(_ path: String, _ args: [String]) throws {
        let job = Process(); job.executableURL = URL(fileURLWithPath: path); job.arguments = args
        job.standardOutput = FileHandle.nullDevice; job.standardError = FileHandle.nullDevice
        try job.run(); job.waitUntilExit()
        guard job.terminationStatus == 0 else { throw nativeFailure("Fixture step failed: \(path)") }
    }
    static func bundle(_ app: URL, revision: Character) throws -> StagingInstaller.Identity {
        try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try files.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Contents/MacOS/Silkwire").path)
        let info: [String: Any] = ["CFBundleExecutable": "Silkwire", "CFBundleIdentifier": "app.silkwire.staging", "CFBundlePackageType": "APPL", "SilkwireEnvironment": "staging", "SilkwireGitRevision": String(repeating: revision, count: 40)]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try shell("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", app.path])
        return try StagingInstaller.identify(app)
    }
    static func message(_ text: String, seq: Int, in library: URL, attachment: Bool = false) throws {
        let folder = library.appendingPathComponent("SQLite Library")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = try LibraryDatabase(url: folder.appendingPathComponent("Library.sqlite"))
        let media = FolderMedia(directory: folder.appendingPathComponent("Media"))
        if seq == 0 { try database.saveConversation(["id": "room", "projectID": "project", "title": "Synthetic room", "draft": "old draft"], position: 0, media: media) }
        var value: [String: Any] = ["id": "message-\(seq)", "author": "Jason", "text": text, "state": "sent", "createdAt": Date().timeIntervalSinceReferenceDate]
        if attachment { value["attachments"] = [["name": "note.txt", "data": Data("synthetic attachment".utf8).base64EncodedString()]] }
        try database.saveMessage(value, conversationID: "room", seq: seq, media: media)
    }
    /// An old app and its library, then a newer app, a newer message, and a library that fails its
    /// check (a saved attachment has gone), so a restore is allowed.
    static func place(_ name: String) throws -> Place {
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("failed-recovery-" + name + "-" + UUID().uuidString.prefix(8))
        let installer = StagingInstaller(applications: root.appendingPathComponent("Applications"), library: root.appendingPathComponent("Library"), processPaths: { [] })
        let oldApp = root.appendingPathComponent("old.app"), newApp = root.appendingPathComponent("new.app")
        let old = try bundle(oldApp, revision: "a"), new = try bundle(newApp, revision: "b")
        try message("old message", seq: 0, in: installer.library)
        _ = try installer.install(candidate: oldApp, reviewed: old)
        let receipt = try installer.install(candidate: newApp, reviewed: new)
        let backup = StagingInstaller.Backup(path: URL(fileURLWithPath: receipt["backup"] as! String), identity: old, savedAt: nil)
        try message("newer message", seq: 1, in: installer.library, attachment: true)
        try files.removeItem(at: installer.library.appendingPathComponent("SQLite Library/Media"))
        return Place(root: root, installer: installer, old: old, new: new, newApp: newApp, backup: backup)
    }

    static func main() throws {
        setbuf(stdout, nil)
        if let path = ProcessInfo.processInfo.environment["SILKWIRE_FAILED_RECOVERY_CHILD"] { try crashChild(URL(fileURLWithPath: path)) }
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL " + label) } }

        // MARK: 1. The save fails right after the move.
        do {
            let place = try place("save")
            let before = try place.libraryBytes()
            var reached = false, message = ""
            do { _ = try place.recover { if isJustAfterMove($0) { reached = !files.fileExists(atPath: place.library.path); throw SaveFailed() } } }
            catch { message = error.localizedDescription }
            check(reached, "1: the record's save fails just after the library moved to Later Library")
            check(message.hasPrefix("Recovery failed."), "1: the recovery reports that it failed: \(message)")
            check(place.installer.installed()?.manifestSHA256 == place.new.manifestSHA256, "1: the app that was installed is back")
            check((try? place.libraryBytes()) == before, "1: the library that was in place is back, byte for byte")
            check(place.later().isEmpty, "1: nothing is left in Later Library")
            check(!place.installer.hasInterruptedOperation, "1: with both confirmed back, the record is cleared")
            // Nothing is stuck: the same recovery then works.
            let receipt = try place.recover()
            check(place.installer.installed()?.manifestSHA256 == place.old.manifestSHA256 && receipt["repairedInterrupted"] == nil, "1: the same recovery works afterwards")
            check((try? StagingInstaller.manifest(URL(fileURLWithPath: receipt["laterLibraryRetained"] as? String ?? "/nonexistent"))) == before, "1: and keeps the newer library in Later Library, byte for byte")
        }

        // MARK: 2. The save fails and neither can be put back yet: the record stays, the next run repairs.
        do {
            let place = try place("blocked")
            let before = try place.libraryBytes()
            var folder: URL?
            do {
                _ = try place.recover { record in
                    guard isJustAfterMove(record), let later = record.laterLibrary else { return }
                    folder = URL(fileURLWithPath: later).deletingLastPathComponent()
                    try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder!.path)
                    throw SaveFailed()
                }
                check(false, "2: the recovery should fail")
            } catch { check(error.localizedDescription.contains("The next install or rollback first puts back"), "2: it says what is still out of place: \(error.localizedDescription)") }
            check(!files.fileExists(atPath: place.library.path) && place.later().count == 1, "2: the library could not be put back, and is still whole in Later Library")
            check(place.installer.hasInterruptedOperation, "2: the record is kept")
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder!.path)
            let receipt = try place.installer.install(candidate: place.newApp, reviewed: place.new)
            let repaired = receipt["repairedInterrupted"] as? String ?? ""
            let retained = (receipt["previous"] as? [String: Any])?["manifestSHA256"] as? String
            check(repaired.contains("The library in place before the rollback was put back.") && repaired.contains("previously installed Staging app was put back"), "2: the next run repairs both first: \(repaired)")
            check(retained == place.new.manifestSHA256 && (try? place.libraryBytes()) == before, "2: the app and the library both ended where they started")
            check(!place.installer.hasInterruptedOperation, "2: only then is the record cleared")
        }

        // MARK: 3. Only the app can't be put back: the library is back, the record still stays.
        do {
            let place = try place("app")
            let before = try place.libraryBytes()
            do {
                _ = try place.recover { record in
                    guard isJustAfterMove(record) else { return }
                    try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: place.installer.applications.path)
                    throw SaveFailed()
                }
            } catch {}
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: place.installer.applications.path)
            check((try? place.libraryBytes()) == before && place.installer.installed()?.manifestSHA256 == place.old.manifestSHA256, "3: the library is back but the app is not")
            check(place.installer.hasInterruptedOperation, "3: the record is kept until both are")
            let receipt = try place.installer.install(candidate: place.newApp, reviewed: place.new)
            check((receipt["previous"] as? [String: Any])?["manifestSHA256"] as? String == place.new.manifestSHA256 && (try? place.libraryBytes()) == before && !place.installer.hasInterruptedOperation, "3: the next run puts the app back too, then clears the record")
        }

        // MARK: 4. A crash right after the move, then the next repair.
        for opened in [false, true] {
            let label = opened ? "4 (Staging opened in between)" : "4"
            let place = try place("crash")
            let before = try place.libraryBytes()
            let child = Process(); child.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
            var environment = ProcessInfo.processInfo.environment; environment["SILKWIRE_FAILED_RECOVERY_CHILD"] = place.root.path
            try ownTestRoot(&environment, beside: place.root)
            child.environment = environment
            try child.run(); child.waitUntilExit()
            check(child.terminationStatus == 75, label + ": a separate process dies right after the move (exit \(child.terminationStatus))")
            check(!files.fileExists(atPath: place.library.path) && place.later().count == 1 && place.installer.hasInterruptedOperation, label + ": the library is in Later Library and the record survives the crash")
            if opened { // The app left in place by the crash made itself an empty library.
                try files.createDirectory(at: place.library, withIntermediateDirectories: true)
                try Data("started empty".utf8).write(to: place.library.appendingPathComponent("made-after-crash.txt"))
            }
            let receipt = try place.installer.install(candidate: place.newApp, reviewed: place.new)
            let repaired = receipt["repairedInterrupted"] as? String ?? ""
            check(repaired.contains("The library in place before the rollback was put back."), label + ": the next run repairs first: \(repaired)")
            check((receipt["previous"] as? [String: Any])?["manifestSHA256"] as? String == place.new.manifestSHA256, label + ": the app is the one that was installed before the rollback")
            check((try? place.libraryBytes()) == before, label + ": the library is the one from before the rollback, byte for byte")
            check(!place.installer.hasInterruptedOperation && place.later().isEmpty, label + ": the record is cleared once both are back")
            if opened {
                let kept = place.folders("before-recovery").flatMap { (try? files.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }.filter { $0.lastPathComponent.hasPrefix("Incomplete Restored Library") }
                check(kept.count == 1 && files.fileExists(atPath: kept[0].appendingPathComponent("made-after-crash.txt").path), label + ": the library made in between is kept aside, not deleted")
            }
        }

        // MARK: 5. A repair that can't find the library never erases the record.
        do {
            let place = try place("lost")
            var later: String?
            do { _ = try place.recover { record in
                guard isJustAfterMove(record), let path = record.laterLibrary else { return }
                later = path
                try files.moveItem(atPath: path, toPath: place.root.appendingPathComponent("elsewhere").path)
                throw SaveFailed()
            } } catch {}
            check(place.installer.hasInterruptedOperation, "5: with the library nowhere to be found, the record is kept")
            var message = ""
            do { _ = try place.installer.install(candidate: place.newApp, reviewed: place.new) } catch { message = error.localizedDescription }
            check(message.contains("The library is not back") && place.installer.hasInterruptedOperation, "5: the next install stops and says so: \(message)")
            try files.moveItem(atPath: place.root.appendingPathComponent("elsewhere").path, toPath: later!)
            _ = try place.installer.install(candidate: place.newApp, reviewed: place.new)
            check(files.fileExists(atPath: place.library.path) && !place.installer.hasInterruptedOperation, "5: once it is back in Later Library, the repair finishes")
        }

        print("\(checks - failures)/\(checks) failed-recovery checks passed")
        if failures > 0 { exit(1) }
    }

    /// Runs the parent's recovery and dies at the save right after the move.
    /// Under Scripts/test.swift every test process needs a fresh synthetic root of its own, the
    /// child included: the same private folder, marker and empty places the runner makes.
    static func ownTestRoot(_ environment: inout [String: String], beside place: URL) throws {
        guard environment["SILKWIRE_ISOLATED_ROOT"] != nil else { return }
        let root = place.deletingLastPathComponent().appendingPathComponent("child-" + UUID().uuidString), token = UUID().uuidString
        for folder in [root, root.appendingPathComponent("Home"), root.appendingPathComponent("tmp")] {
            try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard files.createFile(atPath: root.appendingPathComponent("SILKWIRE-SYNTHETIC-ROOT").path, contents: Data("Silkwire synthetic test storage v1\n\(token)\n".utf8), attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        environment["SILKWIRE_ISOLATED_ROOT"] = root.path; environment["SILKWIRE_ISOLATED_TOKEN"] = token
        environment["HOME"] = root.appendingPathComponent("Home").path; environment["CFFIXED_USER_HOME"] = environment["HOME"]
        environment["TMPDIR"] = root.appendingPathComponent("tmp").path + "/"
        environment["SILKWIRE_DEV_DATA"] = root.appendingPathComponent("Library").path
    }
    static func crashChild(_ root: URL) throws -> Never {
        var installer = StagingInstaller(applications: root.appendingPathComponent("Applications"), library: root.appendingPathComponent("Library"), processPaths: { [] })
        installer.beforeRecordSave = { if isJustAfterMove($0) { _exit(75) } }
        guard let backup = installer.listBackups().first(where: { $0.identity?.revision.hasPrefix("a") == true }) else { exit(70) }
        let review = try installer.reviewLibraryRecovery(backup: backup)
        _ = try installer.recover(backup: backup, reviewed: backup.identity!, libraryApproval: review.fingerprint)
        exit(0)
    }
}
