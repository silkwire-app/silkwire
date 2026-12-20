import Foundation

// The launch guard (Jason, Nov 13; ORDER.md part B, plus Codex's Roll Back requirement).
//
//  1. A new build opened from a work folder stops at the guard: nothing in the library is
//     read (the record reader is never called) or written (library manifest identical).
//  2. An older guarded build refuses a library last used by a newer one, without writing;
//     a build without a build time refuses any recorded library; an unreadable record refuses.
//  3. Private test copies (agent test, remote test), the verification build and the
//     development build are never checked and launch as before.
//  4. Installed-copy detection is tested with an injected path, never /Applications.
//  5. Roll Back (Codex): an older app put in place without its library still stops at the
//     guard; the installer's verified restore brings back the library backup taken before
//     the newer build first opened it, so the older build then opens it.
//  6. A work-folder run needs both switches and a throwaway library away from the live one.
//  7. Wiring: the guard runs before SwiftUI and before the library is opened.
//
// Throwaway folders under TMPDIR only; no real provider, account or library is touched.

@main struct LaunchGuardTests {
    nonisolated(unsafe) static var failures = 0, passes = 0
    static func check(_ ok: Bool, _ what: String) {
        if ok { passes += 1; print("ok   " + what) } else { failures += 1; print("FAIL " + what) }
    }
    static let files = FileManager.default
    static func manifest(_ folder: URL) -> [String: Data] {
        var out: [String: Data] = [:]
        guard let walk = files.enumerator(at: folder, includingPropertiesForKeys: nil) else { return out }
        for case let url as URL in walk { if let data = try? Data(contentsOf: url) { out[String(url.path.dropFirst(folder.path.count))] = data } }
        return out
    }
    static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    static func writeRecord(_ builtAt: Date, _ revision: String, in library: URL) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(LaunchGuard.Record(builtAt: builtAt, revision: revision)).write(to: library.appendingPathComponent(LaunchGuard.recordName))
    }

    static func main() {
        let root = SilkwireTemporary.directory.appendingPathComponent("LaunchGuardTests-" + UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: root) }
        do {
            let live = root.appendingPathComponent("Silkwire Staging", isDirectory: true)
            let applications = root.appendingPathComponent("Applications", isDirectory: true)
            let installed = applications.appendingPathComponent("Silkwire Staging.app", isDirectory: true)
            let workCopy = root.appendingPathComponent("work/output/staging/Silkwire Staging.app", isDirectory: true)
            for folder in [live, installed, workCopy] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
            try Data("conversations".utf8).write(to: live.appendingPathComponent("library.sqlite"))
            let liveEnv = WorkspaceEnvironment(staging: true, library: live)
            let old = LaunchGuard.Build(builtAt: date("2026-11-01T10:00:00Z"), revision: String(repeating: "a", count: 40))
            let new = LaunchGuard.Build(builtAt: date("2026-11-13T18:00:00Z"), revision: String(repeating: "b", count: 40))
            try writeRecord(new.builtAt!, new.revision, in: live)

            // 1. Work-folder copy: stops, reads nothing, writes nothing.
            var reads = 0
            let before = manifest(live)
            let refusal = LaunchGuard.check(environment: liveEnv, live: live, bundle: workCopy, installed: installed, own: new) { reads += 1; return LaunchGuard.readRecord(library: $0) }
            check(refusal?.kind == .notInstalledCopy, "a new build opened from a work folder stops at the guard")
            check(reads == 0, "…before any library file is read (not even the record)")
            check(manifest(live) == before, "…and the library is byte-for-byte unchanged")
            check(refusal?.offersInstalledCopy == true && refusal?.title == "This is not the installed copy of Silkwire Staging", "it offers the installed copy, with the agreed title")
            let missing = LaunchGuard.check(environment: liveEnv, live: live, bundle: workCopy, installed: root.appendingPathComponent("Nowhere/Silkwire Staging.app"), own: new) { _ in nil }
            check(missing?.kind == .notInstalledCopy && missing?.offersInstalledCopy == false, "with no installed copy it offers only Quit")

            // 4. Installed-copy detection, injected path (a link to it counts as the same copy).
            let link = root.appendingPathComponent("Link to Staging.app")
            try files.createSymbolicLink(at: link, withDestinationURL: installed)
            check(LaunchGuard.check(environment: liveEnv, live: live, bundle: installed, installed: installed, own: new) == nil, "the installed copy opens a library it last used")
            check(LaunchGuard.check(environment: liveEnv, live: live, bundle: link, installed: installed, own: new) == nil, "a link to the installed copy is the installed copy")
            check(LaunchGuard.check(environment: liveEnv, live: live, bundle: applications.appendingPathComponent("Silkwire Staging copy.app"), installed: installed, own: new)?.kind == .notInstalledCopy,
                  "a copy beside it in Applications is not the installed copy")

            // 2. Older build refuses a newer library, without writing.
            let before2 = manifest(live)
            let older = LaunchGuard.check(environment: liveEnv, live: live, bundle: installed, installed: installed, own: old)
            if case .newerLibrary(let record)? = older?.kind { check(record.builtAt == new.builtAt, "an older installed build refuses a library last used by a newer one") } else { check(false, "an older installed build refuses a library last used by a newer one") }
            check(older?.title == "This library was last used by a newer Silkwire" && older?.offersInstalledCopy == false, "…with the agreed title, and no 'open the installed copy' loop when it is the installed copy")
            check(manifest(live) == before2, "…and writes nothing")
            let undated = LaunchGuard.check(environment: liveEnv, live: live, bundle: installed, installed: installed, own: LaunchGuard.Build(builtAt: nil, revision: ""))
            if case .unknownBuildTime? = undated?.kind { check(true, "a build with no build time refuses a recorded library (fail closed)") } else { check(false, "a build with no build time refuses a recorded library (fail closed)") }
            check(older?.detail(bundle: installed, own: old).contains("Roll Back") == true, "the message points to Update › Roll Back for going back on purpose")
            let broken = root.appendingPathComponent("Broken", isDirectory: true); try files.createDirectory(at: broken, withIntermediateDirectories: true)
            try Data("not json".utf8).write(to: broken.appendingPathComponent(LaunchGuard.recordName))
            check(LaunchGuard.check(environment: WorkspaceEnvironment(staging: true, library: broken), live: broken, bundle: installed, installed: installed, own: new) != nil,
                  "an unreadable record counts as newer than any build")
            check((try? LaunchGuard.remember(new, library: broken)) == false, "…and is never overwritten")
            // A record that cannot be read at all is not "no record" (Codex's review, Nov 13).
            let folderRecord = root.appendingPathComponent("FolderRecord", isDirectory: true)
            try files.createDirectory(at: folderRecord.appendingPathComponent(LaunchGuard.recordName), withIntermediateDirectories: true)
            check(LaunchGuard.readRecord(library: folderRecord)?.builtAt == .distantFuture, "a record that can't be read (a folder in its place) fails closed, not 'no record'")
            check(LaunchGuard.check(environment: WorkspaceEnvironment(staging: true, library: folderRecord), live: folderRecord, bundle: installed, installed: installed, own: new) != nil,
                  "…so the installed copy stops")
            let locked = root.appendingPathComponent("Locked", isDirectory: true); try files.createDirectory(at: locked, withIntermediateDirectories: true)
            try writeRecord(old.builtAt!, old.revision, in: locked)
            let lockedRecord = locked.appendingPathComponent(LaunchGuard.recordName)
            try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedRecord.path)
            check(LaunchGuard.readRecord(library: locked)?.builtAt == .distantFuture, "a record without read permission fails closed, even though its contents would have allowed this build")
            check(LaunchGuard.check(environment: WorkspaceEnvironment(staging: true, library: locked), live: locked, bundle: installed, installed: installed, own: new) != nil,
                  "…so the installed copy stops")
            check((try? LaunchGuard.remember(new, library: locked)) == false, "…and the unreadable record is not replaced")
            try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lockedRecord.path)
            check(LaunchGuard.readRecord(library: root.appendingPathComponent("NoSuchLibrary", isDirectory: true)) == nil, "only a record that is truly absent counts as no record")
            // Saving the record must succeed, or startup stops (Codex's second finding, Nov 13).
            struct SaveFailed: Error {}
            let refusedSave = LaunchGuard.recordOrRefuse(new, library: root.appendingPathComponent("Anywhere"), installed: installed) { _, _ in throw SaveFailed() }
            if case .cannotRecord? = refusedSave?.kind { check(true, "a failed save of the record is a refusal, not ignored") } else { check(false, "a failed save of the record is a refusal, not ignored") }
            check(refusedSave?.offersInstalledCopy == false && refusedSave?.title == "Silkwire couldn't mark your library as opened by this build", "…with its own title and only Quit")
            let readOnly = root.appendingPathComponent("ReadOnly", isDirectory: true); try files.createDirectory(at: readOnly, withIntermediateDirectories: true)
            try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.path)
            let realFailure = LaunchGuard.recordOrRefuse(new, library: readOnly, installed: installed)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnly.path)
            if case .cannotRecord? = realFailure?.kind { check(true, "a library folder that can't be written stops startup") } else { check(false, "a library folder that can't be written stops startup") }
            check(LaunchGuard.readRecord(library: readOnly) == nil, "…and leaves no partial record behind")
            let brandNew = root.appendingPathComponent("BrandNew/Library", isDirectory: true)
            check(LaunchGuard.recordOrRefuse(new, library: brandNew, installed: installed) == nil && LaunchGuard.readRecord(library: brandNew)?.revision == new.revision, "a brand-new library (no folder yet) is created and marked, so first launch still works")
            check(LaunchGuard.recordOrRefuse(new, library: brandNew, installed: installed) == nil && LaunchGuard.readRecord(library: brandNew)?.revision == new.revision, "nothing to save is not a failure")
            // The record changes between the first look and the lock (Codex's third finding, Nov 13).
            let racing = root.appendingPathComponent("Racing", isDirectory: true); try files.createDirectory(at: racing, withIntermediateDirectories: true)
            let racingEnv = WorkspaceEnvironment(staging: true, library: racing)
            check(LaunchGuard.check(environment: racingEnv, live: racing, bundle: installed, installed: installed, own: old) == nil, "first look: no record yet, so the older build passes")
            try writeRecord(new.builtAt!, new.revision, in: racing)
            let beforeRace = manifest(racing)
            let underLock = LaunchGuard.check(environment: racingEnv, live: racing, bundle: installed, installed: installed, own: old) ?? LaunchGuard.recordOrRefuse(old, library: racing, installed: installed)
            if case .newerLibrary(let record)? = underLock?.kind { check(record.builtAt == new.builtAt, "the recheck under the lock refuses once a newer record has appeared") } else { check(false, "the recheck under the lock refuses once a newer record has appeared") }
            let atSave = LaunchGuard.recordOrRefuse(old, library: racing, installed: installed)
            if case .newerLibrary? = atSave?.kind { check(true, "even the save step alone refuses a newer record instead of silently continuing") } else { check(false, "even the save step alone refuses a newer record instead of silently continuing") }
            check(manifest(racing) == beforeRace, "…and the newer record is left untouched")
            if case .unknownBuildTime? = LaunchGuard.recordOrRefuse(LaunchGuard.Build(builtAt: nil, revision: ""), library: racing, installed: installed)?.kind { check(true, "a build with no build time is refused at the save step too") } else { check(false, "a build with no build time is refused at the save step too") }
            // The store's step, and two builds arriving one after the other in either order (Codex's fourth finding, Nov 13).
            var wrote = 0
            check(LaunchGuard.admit(environment: WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Agent/Library"), agentTest: true), live: live, bundle: installed, installed: installed, own: old, write: { _, _ in wrote += 1; return true }) == nil && wrote == 0,
                  "the store's step does nothing for a private test copy: no check, no record")
            func pair(_ name: String) throws -> (URL, WorkspaceEnvironment) { let folder = root.appendingPathComponent(name, isDirectory: true); try files.createDirectory(at: folder, withIntermediateDirectories: true); return (folder, WorkspaceEnvironment(staging: true, library: folder)) }
            let (newFirst, newFirstEnv) = try pair("NewFirst")
            check(LaunchGuard.check(environment: newFirstEnv, live: newFirst, bundle: installed, installed: installed, own: old) == nil && LaunchGuard.check(environment: newFirstEnv, live: newFirst, bundle: installed, installed: installed, own: new) == nil, "both builds pass the launcher's first look at an unmarked library")
            check(LaunchGuard.admit(environment: newFirstEnv, live: newFirst, bundle: installed, installed: installed, own: new) == nil && LaunchGuard.readRecord(library: newFirst)?.revision == new.revision, "newer build first: admitted and recorded")
            if case .newerLibrary? = LaunchGuard.admit(environment: newFirstEnv, live: newFirst, bundle: installed, installed: installed, own: old)?.kind { check(true, "…then the older build is refused at the store, though it passed the first look") } else { check(false, "…then the older build is refused at the store, though it passed the first look") }
            let (oldFirst, oldFirstEnv) = try pair("OldFirst")
            check(LaunchGuard.admit(environment: oldFirstEnv, live: oldFirst, bundle: installed, installed: installed, own: old) == nil && LaunchGuard.admit(environment: oldFirstEnv, live: oldFirst, bundle: installed, installed: installed, own: new) == nil && LaunchGuard.readRecord(library: oldFirst)?.revision == new.revision, "older build first, then newer: both admitted in turn and the record ends at the newer build")
            if case .newerLibrary? = LaunchGuard.admit(environment: oldFirstEnv, live: oldFirst, bundle: installed, installed: installed, own: old)?.kind { check(true, "…and the older build cannot come back afterwards") } else { check(false, "…and the older build cannot come back afterwards") }
            let (unsaved, unsavedEnv) = try pair("Unsaved")
            struct StoreSaveFailed: Error {}
            if case .cannotRecord? = LaunchGuard.admit(environment: unsavedEnv, live: unsaved, bundle: installed, installed: installed, own: new, write: { _, _ in throw StoreSaveFailed() })?.kind { check(true, "a failed save at the store's step refuses before the library is opened") } else { check(false, "a failed save at the store's step refuses before the library is opened") }
            check(LaunchGuard.admit(environment: unsavedEnv, live: unsaved, bundle: workCopy, installed: installed, own: new, write: { _, _ in wrote += 1; return true })?.kind == .notInstalledCopy && wrote == 0, "a copy that isn't installed is refused at the store's step too, and nothing is saved")

            // The record only moves forward; "older" is build time, never Git hash order.
            let fresh = root.appendingPathComponent("Fresh", isDirectory: true); try files.createDirectory(at: fresh, withIntermediateDirectories: true)
            let freshEnv = WorkspaceEnvironment(staging: true, library: fresh)
            check(LaunchGuard.check(environment: freshEnv, live: fresh, bundle: installed, installed: installed, own: old) == nil, "a library with no record yet opens (libraries from before the guard)")
            check((try? LaunchGuard.remember(old, library: fresh)) == true && LaunchGuard.readRecord(library: fresh)?.builtAt == old.builtAt, "the first build to open it is recorded")
            check((try? LaunchGuard.remember(new, library: fresh)) == true && LaunchGuard.readRecord(library: fresh)?.revision == new.revision, "a newer build moves the record forward")
            check((try? LaunchGuard.remember(old, library: fresh)) == false && LaunchGuard.readRecord(library: fresh)?.builtAt == new.builtAt, "an older build never moves it back")
            check((try? LaunchGuard.remember(LaunchGuard.Build(builtAt: nil, revision: "x"), library: fresh)) == false, "a build with no build time never writes")
            let laterButLowerHash = LaunchGuard.Build(builtAt: date("2026-11-14T09:00:00Z"), revision: String(repeating: "0", count: 40))
            check(LaunchGuard.check(environment: freshEnv, live: fresh, bundle: installed, installed: installed, own: laterButLowerHash) == nil, "a later build opens it even when its Git hash sorts lower")

            // 3. Private test copies and other builds are never checked.
            var testReads = 0
            let reader: (URL) -> LaunchGuard.Record? = { _ in testReads += 1; return nil }
            check(LaunchGuard.check(environment: WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Agent/Library"), agentTest: true), live: live, bundle: workCopy, installed: installed, own: old, readRecord: reader) == nil,
                  "a private agent-test copy launches as before")
            check(LaunchGuard.check(environment: WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Remote"), remoteTest: true), live: live, bundle: workCopy, installed: installed, own: old, readRecord: reader) == nil,
                  "a private remote-test copy launches as before")
            check(LaunchGuard.check(environment: WorkspaceEnvironment(staging: true, library: live, agentTest: true), live: live, bundle: workCopy, installed: installed, own: old, readRecord: reader) == nil,
                  "a test copy is never treated as the live library")
            check(LaunchGuard.check(environment: WorkspaceEnvironment(staging: false, library: root.appendingPathComponent("Dev")), live: live, bundle: workCopy, installed: installed, own: old, readRecord: reader) == nil,
                  "the development and verification builds are not checked")
            check(testReads == 0, "…and none of them reads a record")

            // 5. Roll Back (Codex): must not bypass the newer-library guard.
            let rollLive = root.appendingPathComponent("Roll/Silkwire Staging", isDirectory: true)
            let backupFolder = root.appendingPathComponent("Roll/Backups/before-install", isDirectory: true)
            try files.createDirectory(at: rollLive, withIntermediateDirectories: true); try files.createDirectory(at: backupFolder, withIntermediateDirectories: true)
            try Data("old data".utf8).write(to: rollLive.appendingPathComponent("library.sqlite"))
            let rollEnv = WorkspaceEnvironment(staging: true, library: rollLive)
            _ = try LaunchGuard.remember(old, library: rollLive)
            // Installing the newer build: the installer copies the whole library first (matched backup)…
            try files.copyItem(at: rollLive, to: backupFolder.appendingPathComponent("Library"))
            // …then the newer build opens it and records itself.
            check(LaunchGuard.check(environment: rollEnv, live: rollLive, bundle: installed, installed: installed, own: new) == nil, "the newer installed build opens the library")
            _ = try LaunchGuard.remember(new, library: rollLive)
            try Data("new data".utf8).write(to: rollLive.appendingPathComponent("library.sqlite"))
            // Only the app is put back (no library restore): still refused, nothing written.
            let appOnly = manifest(rollLive)
            check(LaunchGuard.check(environment: rollEnv, live: rollLive, bundle: installed, installed: installed, own: old) != nil, "an older app put back without its library still stops at the guard")
            check(manifest(rollLive) == appOnly, "…and the newer library is untouched")
            // The installer's verified restore puts back the matched library backup.
            try files.removeItem(at: rollLive)
            try files.copyItem(at: backupFolder.appendingPathComponent("Library"), to: rollLive)
            check(LaunchGuard.readRecord(library: rollLive)?.builtAt == old.builtAt, "the restored library carries the record from before the newer build opened it")
            check(LaunchGuard.check(environment: rollEnv, live: rollLive, bundle: installed, installed: installed, own: old) == nil, "so the older build opens the compatible library after a verified restore")
            check((try? String(contentsOf: rollLive.appendingPathComponent("library.sqlite"), encoding: .utf8)) == "old data", "…which is the library it matched, not the newer one")
            // The runner starts every suite in the repository root (Scripts/test.swift).
            let source = { (name: String) in (try? String(contentsOfFile: name, encoding: .utf8)) ?? "" }
            let installer = source("Sources/Silkwire/StagingInstaller.swift")
            check(installer.contains("try FileManager.default.copyItem(at: library, to: snapshot)")
                  && installer.contains("try FileManager.default.copyItem(at: backup.path.deletingLastPathComponent().appendingPathComponent(\"Library\"), to: library)"),
                  "the installer backs up and restores the whole library folder, so the record travels with it")
            let appOnlyRecovery = installer.components(separatedBy: "func restoreUnclaimedApp(").dropFirst().first?.components(separatedBy: "private func rollback(").first ?? ""
            check(appOnlyRecovery.contains("LibraryBuildRecord.read(in: library)") &&
                  appOnlyRecovery.contains("current.builtAt == prior.builtAt") &&
                  appOnlyRecovery.contains("renamex_np(stage.path, target.path") &&
                  !appOnlyRecovery.contains(".write(") && !appOnlyRecovery.contains("moveItem(at: library"),
                  "app-only recovery checks the build record and exchanges only the app")

            // 6. Work-folder runs: both switches, absolute, away from the live library and Application Support.
            let home = root.appendingPathComponent("Home", isDirectory: true)
            let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
            let liveInHome = support.appendingPathComponent("Silkwire Staging", isDirectory: true)
            try files.createDirectory(at: liveInHome, withIntermediateDirectories: true)
            let scratch = root.appendingPathComponent("Scratch Library", isDirectory: true).path
            func throwaway(_ vars: [String: String]) -> URL? { LaunchGuard.throwawayLibrary(vars, live: liveInHome, home: home) }
            check(throwaway([LaunchGuard.throwawaySwitch: scratch]) == nil, "a throwaway library alone is not enough")
            check(throwaway([LaunchGuard.workFolderSwitch: "1"]) == nil, "the switch alone is not enough")
            check(throwaway([LaunchGuard.workFolderSwitch: "1", LaunchGuard.throwawaySwitch: scratch])?.path == scratch, "both together select the throwaway library")
            check(throwaway([LaunchGuard.workFolderSwitch: "1", LaunchGuard.throwawaySwitch: liveInHome.path]) == nil, "never the live library")
            check(throwaway([LaunchGuard.workFolderSwitch: "1", LaunchGuard.throwawaySwitch: liveInHome.appendingPathComponent("Sub").path]) == nil, "never inside it")
            check(throwaway([LaunchGuard.workFolderSwitch: "1", LaunchGuard.throwawaySwitch: support.appendingPathComponent("Silkwire").path]) == nil, "never any app's Application Support data (the stable app's included)")
            check(throwaway([LaunchGuard.workFolderSwitch: "1", LaunchGuard.throwawaySwitch: "Scratch"]) == nil, "never a relative path")
            check(throwaway([LaunchGuard.workFolderSwitch: "yes", LaunchGuard.throwawaySwitch: scratch]) == nil, "the switch must be exactly 1")
            let scratchEnv = WorkspaceEnvironment(staging: true, library: URL(fileURLWithPath: scratch))
            check(LaunchGuard.check(environment: scratchEnv, live: live, bundle: workCopy, installed: installed, own: new) == nil, "a work-folder run on a throwaway library launches")

            // 7. Wiring.
            let app = source("Sources/Silkwire/SilkwireApp.swift")
            check(app.contains("@main\n#endif\nenum SilkwireLauncher") && !app.contains("@main struct SilkwireNativeApp"), "the app starts at the launcher, not at SwiftUI")
            let launcher = app.components(separatedBy: "enum SilkwireLauncher {").dropFirst().first?.components(separatedBy: "@MainActor enum LaunchGuardWindow").first ?? ""
            if let guardAt = launcher.range(of: "LaunchGuard.check(environment: environment, own: own)"), let start = launcher.range(of: "SilkwireNativeApp.main()") {
                check(guardAt.lowerBound < start.lowerBound && launcher.contains("LaunchGuardWindow.run(refusal, own: own)\n            return"), "the guard runs, and a refusal returns, before SwiftUI and the library store start")
            } else { check(false, "the guard runs, and a refusal returns, before SwiftUI and the library store start") }
            check(!launcher.contains("startupLock") && !launcher.contains("recordOrRefuse") && !launcher.contains("LaunchGuard.remember"), "the launcher only looks: it takes no lock and saves nothing, so there is no gap between its lock and the store's")
            let store = source("Sources/Silkwire/ConversationStore.swift")
            let opening = store.components(separatedBy: "takeStartupLock() : -1").dropFirst().first ?? ""
            func inOrder(_ parts: [String]) -> Bool {
                var from = opening.startIndex
                for part in parts {
                    guard let found = opening.range(of: part, range: from..<opening.endIndex) else { return false }
                    from = found.upperBound
                }
                return true
            }
            check(inOrder(["defer { if updating >= 0 { Darwin.close(updating) } }", "LaunchGuard.check(environment: environment)", "flock(lockFD, LOCK_EX | LOCK_NB) == 0", "try readStartupWorkspace()", "LaunchGuard.commitStartup(library: directory)", "try openSQLiteLibrary()"]),
                  "under both locks, startup validates read-only, claims the library, then opens the writer")
            check(inOrder(["if !opened { Darwin.close(lockFD); lockFD = -1 }", "LaunchGuard.commitStartup(library: directory)", "storageError = ", "refusal.message", "return", "try openSQLiteLibrary()"]), "a failed claim releases the lock, says why, and returns before opening the writer")
            let switches = [LaunchGuard.workFolderSwitch: "1", LaunchGuard.throwawaySwitch: scratch]
            check(WorkspaceEnvironment.stagingSelection(variables: switches, bundle: link, installed: installed, live: live).library == WorkspaceEnvironment.refusedThrowaway,
                  "a link to the installed copy cannot take a throwaway library")
            check(WorkspaceEnvironment.stagingSelection(variables: switches, bundle: workCopy, installed: installed, live: live).diagnostic,
                  "a copy outside Applications can take a throwaway library")
        } catch {
            check(false, "fixture setup: \(error)")
        }
        print("\(passes) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
