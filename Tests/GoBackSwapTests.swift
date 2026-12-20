import Foundation

// Installer fix 1: going back moves aside only the app that was installed when it was reviewed.
// Another install that finishes while the go-back waits for its turn is noticed, and everything is
// left as it was. Synthetic signed bundles, registry and SQLite library in throwaway folders.
// Uses only calls that build 7 has too, so the same file shows the fault there.

private struct Receipt: @unchecked Sendable { let value: [String: Any] }

@main struct GoBackSwapTests {
    static let files = FileManager.default
    static func bundle(_ app: URL, revision: Character) throws {
        try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try files.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Contents/MacOS/Silkwire").path)
        let info: [String: Any] = ["CFBundleExecutable": "Silkwire", "CFBundleIdentifier": "app.silkwire.staging", "CFBundlePackageType": "APPL", "SilkwireEnvironment": "staging", "SilkwireGitRevision": String(repeating: revision, count: 40)]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/codesign"); job.arguments = ["--force", "--sign", "-", "--timestamp=none", app.path]
        job.standardError = FileHandle.nullDevice; try job.run(); job.waitUntilExit()
        guard job.terminationStatus == 0 else { throw nativeFailure("Fixture signing failed") }
    }
    static func say(_ text: String, seq: Int, in library: URL) throws {
        let folder = library.appendingPathComponent("SQLite Library"); try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = try LibraryDatabase(url: folder.appendingPathComponent("Library.sqlite")), media = FolderMedia(directory: folder.appendingPathComponent("Media"))
        if seq == 0 { try database.saveConversation(["id": "room", "projectID": "project", "title": "Synthetic room", "draft": ""], position: 0, media: media) }
        try database.saveMessage(["id": "m\(seq)", "author": "Jason", "text": text, "state": "sent", "createdAt": 818_000_000.0 + Double(seq)], conversationID: "room", seq: seq, media: media)
    }
    struct Place {
        let root: URL, installer: StagingInstaller, backup: StagingInstaller.Backup, old: StagingInstaller.Identity
        /// Every file, folder and link under Applications and Library: kind, permissions, inode and
        /// bytes. The inode shows a file that was moved away and replaced by an equal copy.
        func everything() throws -> [String: String] {
            var result: [String: String] = [:]
            for top in [installer.applications, installer.library] {
                guard let listing = files.enumerator(atPath: top.path) else { continue }
                for case let path as String in listing {
                    let url = top.appendingPathComponent(path)
                    var status = stat(); guard lstat(url.path, &status) == 0 else { throw nativeFailure("Cannot inspect \(path)") }
                    var line = "\(String(status.st_mode, radix: 8)) \(status.st_ino)"
                    if status.st_mode & S_IFMT == S_IFREG { line += " " + StagingInstaller.sha(try Data(contentsOf: url)) }
                    result[top.lastPathComponent + "/" + path] = line
                }
            }
            return result
        }
        func review() throws -> String { try installer.reviewLibraryRecovery(backup: backup).fingerprint }
        func goBack(_ approval: String, askAgain: ((StagingInstaller.LibraryRecoveryReview) -> Bool)? = nil) throws -> [String: Any] {
            try installer.recover(backup: backup, reviewed: old, libraryApproval: approval, askAgain: askAgain)
        }
    }
    /// Build a, then build b over it, then a newer message: going back to a is possible.
    static func place() throws -> Place {
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("swap-" + UUID().uuidString.prefix(8))
        let installer = StagingInstaller(applications: root.appendingPathComponent("Applications"), library: root.appendingPathComponent("Library"), processPaths: { [] })
        let oldApp = root.appendingPathComponent("old.app"), newApp = root.appendingPathComponent("new.app")
        try bundle(oldApp, revision: "a"); try bundle(newApp, revision: "b")
        let old = try StagingInstaller.identify(oldApp)
        try say("old", seq: 0, in: installer.library)
        _ = try installer.install(candidate: oldApp, reviewed: old)
        let receipt = try installer.install(candidate: newApp, reviewed: StagingInstaller.identify(newApp))
        try say("newer", seq: 1, in: installer.library)
        return Place(root: root, installer: installer, backup: .init(path: URL(fileURLWithPath: receipt["backup"] as! String), identity: old, savedAt: nil), old: old)
    }
    /// What an install killed just after it moved the app aside leaves behind.
    static func cutOffInstall(_ place: Place) throws -> StagingInstaller.InterruptedOperation {
        let folder = place.installer.backups.appendingPathComponent("cut-off-before-install")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let aside = folder.appendingPathComponent("Silkwire Staging.app")
        try files.moveItem(at: place.installer.target, to: aside)
        let record = StagingInstaller.InterruptedOperation(action: "install", hadPrevious: true, retainedPrevious: aside.path)
        try write(record, place); return record
    }
    static func write(_ record: StagingInstaller.InterruptedOperation, _ place: Place) throws { try JSONEncoder().encode(record).write(to: place.installer.interruptedMarker) }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL " + label) } }
        func difference(_ before: [String: String], _ after: [String: String]) -> String {
            let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
            return changed.isEmpty ? "" : " [\(changed.count) differ: \(changed.prefix(3).joined(separator: "; "))]"
        }
        /// Changes something after the review, then goes back with that review: it must refuse and touch nothing.
        func refuses(_ label: String, prepare: (Place) throws -> Void = { _ in }, change: (Place) throws -> Void) throws {
            let place = try place(); try prepare(place)
            let approval = try place.review()
            try change(place)
            let before = try place.everything()
            var said = "", asked = false
            do { _ = try place.goBack(approval, askAgain: { _ in asked = true; return true }) } catch { said = error.localizedDescription }
            let after = try place.everything()
            check(!said.isEmpty && !asked && after == before, label + ": refused, nothing touched" + difference(before, after) + (said.isEmpty ? " [it went ahead]" : " (\(said))"))
        }

        // The main one: held at the lock by running work, through the app's own exclusive lane.
        for swapped in [true, false] {
            let place = try place()
            let coordinator = HostExecutionCoordinator(directory: place.root.appendingPathComponent("registry")), lane = StagingInstallLane(coordinator: coordinator)
            let workspace = place.root.appendingPathComponent("job"); try files.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let job = try await coordinator.admit(operationID: UUID(), conversationID: UUID(), kind: .backgroundJob, authorize: { .init(executionRoot: workspace, conflictRoot: workspace) }, mayOperate: { true })
            let approval = try place.review()
            let goingBack = Task { @MainActor in try await lane.run(.rollback, requester: UUID(), resource: place.installer.applications) { Receipt(value: try place.goBack(approval)) } }
            var waiting = false
            for _ in 0..<400 where !waiting { waiting = try await coordinator.admissionState().exclusiveWaiters.count == 1; try await Task.sleep(for: .milliseconds(25)) }
            check(waiting, "the go-back waits at the lock behind a running job")
            let library = try StagingInstaller.manifest(place.installer.library)
            if swapped {
                let other = place.root.appendingPathComponent("other.app"); try bundle(other, revision: "c")
                _ = try place.installer.install(candidate: other, reviewed: StagingInstaller.identify(other))
                check(place.installer.installed()?.revision.first == "c" && (try? StagingInstaller.manifest(place.installer.library)) == library, "meanwhile build c is installed, and the library is the same")
            }
            let before = try place.everything()
            try await coordinator.finish(job, exit: .verified(evidence: "fixture: never dispatched"))
            var said = ""
            do { _ = try await goingBack.value } catch { said = StagingInstallLane.describe(error) }
            let after = try place.everything()
            if swapped {
                check(!said.isEmpty && place.installer.installed()?.revision.first == "c", "released, it refuses and build c stays installed" + (said.isEmpty ? " [it moved build c aside]" : " (\(said))"))
                check(after == before && !place.installer.hasInterruptedOperation, "the app, the library, the backups and the record are exactly as they were" + difference(before, after))
            } else {
                check(said.isEmpty && place.installer.installed()?.manifestSHA256 == place.old.manifestSHA256, "with no swap, the same wait ends in build a going back \(said)")
            }
        }

        // A damaged app is identified by what is on disk, not by being damaged.
        let plist = "Contents/Info.plist", program = "Contents/MacOS/Silkwire"
        func breakIt(_ place: Place) throws { try files.removeItem(at: place.installer.target.appendingPathComponent(plist)) }
        try refuses("a different damaged app (another program)", prepare: breakIt) { try Data("other bytes".utf8).write(to: $0.installer.target.appendingPathComponent(program)) }
        try refuses("a different damaged app (only its permissions differ)", prepare: breakIt) { try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: $0.installer.target.appendingPathComponent(program).path) }
        try refuses("a different damaged app (only an empty folder differs)", prepare: breakIt) { try files.createDirectory(at: $0.installer.target.appendingPathComponent("Contents/Empty"), withIntermediateDirectories: false) }
        try refuses("a damaged app where a healthy one was reviewed", change: breakIt)
        try refuses("an app that appears where none was installed", prepare: { try files.removeItem(at: $0.installer.target) }) { try bundle($0.installer.target, revision: "c") }
        try refuses("an app that has gone since the review") { try files.moveItem(at: $0.installer.target, to: $0.root.appendingPathComponent("gone.app")) }
        try refuses("another app and a newer message together") {
            try files.removeItem(at: $0.installer.target); try bundle($0.installer.target, revision: "c"); try say("later still", seq: 2, in: $0.installer.library)
        }

        // The record of an interrupted operation is part of what was reviewed.
        try refuses("an interrupted install that appeared since the review") { _ = try cutOffInstall($0) }
        try refuses("a record alone that appeared since the review") { try write(.init(action: "install", hadPrevious: true), $0) }
        try refuses("a changed interrupted-operation record", prepare: { _ = try cutOffInstall($0) }) { place in
            var record = place.installer.interruptedOperation()!; record.attempt = UUID(); try write(record, place)
        }
        try refuses("an unreadable record in place of the reviewed one", prepare: { _ = try cutOffInstall($0) }) { try Data("{".utf8).write(to: $0.installer.interruptedMarker) }
        try refuses("a record that has gone since the review", prepare: { _ = try cutOffInstall($0) }) { try files.removeItem(at: $0.installer.interruptedMarker) }

        // What was reviewed still goes through.
        do {
            let place = try place(); try breakIt(place)
            let broken = try StagingInstaller.manifest(place.installer.target), receipt = try place.goBack(place.review())
            check(place.installer.installed()?.manifestSHA256 == place.old.manifestSHA256, "the reviewed damaged app is replaced")
            check(try StagingInstaller.manifest(URL(fileURLWithPath: receipt["retainedPrevious"] as! String)) == broken, "and kept aside as it was")
        }
        do {
            let place = try place(); _ = try cutOffInstall(place)
            let receipt = try place.goBack(place.review())
            check((receipt["repairedInterrupted"] as? String)?.contains("put back") == true && place.installer.installed()?.manifestSHA256 == place.old.manifestSHA256 && !place.installer.hasInterruptedOperation, "the reviewed repair is made, and then build a goes back")
            check((try? StagingInstaller.identify(URL(fileURLWithPath: receipt["retainedPrevious"] as! String)))?.revision.first == "b", "and build b, which the repair put back, is the one kept aside")
        }
        do {
            let place = try place(), approval = try place.review()
            try say("later still", seq: 2, in: place.installer.library)
            var asked = 0
            _ = try place.goBack(approval, askAgain: { _ in asked += 1; return true })
            check(asked == 1 && place.installer.installed()?.manifestSHA256 == place.old.manifestSHA256, "a newer message with the same app still asks again, once")
        }
        print("\(checks - failures)/\(checks) go-back swap checks passed")
        if failures > 0 { exit(1) }
    }
}
