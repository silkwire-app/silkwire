import AppKit
import CryptoKit
import Foundation

// Update only 1 (CC1): Update & Restart → the existing Staging installer. These checks cover what the
// connection adds before the installer's helper is ever started:
//   1. a good release is copied into a private folder and the COPY has the approved checksum; the
//      helper is handed the installer manifest of those same bytes;
//   2. a corrupted build is never offered, and one corrupted after the window showed it is refused
//      with nothing left behind;
//   3. any change to the dock after the window read it (record bytes, release notes, app bytes) stops
//      the job, including a record edit that still approves the same checksum;
//   4. the app running outside Applications refuses before it copies anything;
//   5. after the restart, the report names the approved checksum and the installer's backup, once.
// Signed synthetic bundles in a temporary folder. Nothing is installed and no helper is started.

@main struct UpdateOnlyDeliveryTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("UpdateOnlyDelivery-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        let staging = "app.silkwire.staging"
        let revision = String(repeating: "d", count: 40)
        let older = RunningBuild(bundleID: staging, revision: revision, builtAt: ISO8601DateFormatter().date(from: "2026-12-04T10:00:00Z"), treeSHA256: String(repeating: "0", count: 64))

        func sha(_ data: Data) -> String { BundleTreeHash.hex(SHA256.hash(data: data)) }
        // Signed fixture bundles are made OUTSIDE the sealed run (the sandbox can't read /usr/bin, so
        // neither codesign nor a stock executable is available here) by
        // handoffs/cc1/update-only-1/prepare-fixtures.sh, into this checkout's ignored output/.
        let checkout = ProcessInfo.processInfo.environment["SILKWIRE_SOURCE_CHECKOUT"] ?? ""
        let templates = URL(fileURLWithPath: checkout).appendingPathComponent("output/update-only-fixtures", isDirectory: true)
        func makeApp(_ app: URL, built: String) throws {
            let name = built == "2026-12-04T11:00:00Z" ? "B-1100" : built == "2026-12-04T12:00:00Z" ? "B-1200" : ""
            let template = templates.appendingPathComponent(name + "/Silkwire Staging.app")
            guard !name.isEmpty, files.fileExists(atPath: template.path) else { throw nativeFailure("STOP: no signed fixture at \(template.path). Run prepare-fixtures.sh first.") }
            try files.copyItem(at: template, to: app)
        }
        func record(_ sum: String, built: String, notes: String?) -> String {
            """
            Build: \(revision.prefix(7)) (fixture B).
            Identity: SilkwireGitRevision \(revision), codesign Identifier=\(staging) (adhoc),
              built \(built), bundle tree SHA-256 \(sum).
            \(notes.map { "Release notes SHA-256: " + $0 } ?? "")
            OK TO UPDATE: yes.
            """
        }
        var docks = 0
        /// A dock holding an approved build B (built 11:00Z), with release notes.
        func dock() throws -> (source: UpdateSource, release: VerifiedRelease) {
            docks += 1
            let source = UpdateSource(dock: base.appendingPathComponent("dock-\(docks)", isDirectory: true))
            try files.createDirectory(at: source.dock, withIntermediateDirectories: true)
            let built = "2026-12-04T11:00:00Z"
            try makeApp(source.app, built: built)
            let notes = Data("- Update & Restart installs this exact build\n".utf8)
            try notes.write(to: source.dock.appendingPathComponent(ReleaseNotes.fileName))
            try Data(record(try BundleTreeHash.sha256(source.app), built: built, notes: sha(notes)).utf8).write(to: source.record)
            guard case .available(let release) = source.check(running: older) else { throw nativeFailure("fixture dock \(docks) isn't offered") }
            return (source, release)
        }
        func children(_ folder: URL) -> [String] { ((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

        // 1. The good release: a private copy with the approved checksum, and the manifest of those bytes.
        do {
            let (source, release) = try dock()
            check(release.notes == ["Update & Restart installs this exact build"] && release.notesStatus == .matched, "1a the fixture B is offered as ready, with its notes")
            check(StagingReleaseCopy.dockChange(release) == nil, "1b an untouched dock is exactly what the window read")
            let folder = base.appendingPathComponent("copies-1", isDirectory: true)
            let prepared = try StagingReleaseCopy.prepare(release, in: folder)
            check(prepared.folder.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL && children(folder).count == 1, "1c one private folder under the copies folder")
            let mode = (try? files.attributesOfItem(atPath: prepared.folder.path)[.posixPermissions] as? NSNumber)?.intValue
            check(mode == 0o700, "1d the private folder is 0700 (got \(mode.map { String($0, radix: 8) } ?? "nil"))")
            check((try? BundleTreeHash.sha256(prepared.app)) == release.bundleTreeSHA256, "1e the COPY hashes to the approved bundle tree SHA-256")
            let identity = try StagingInstaller.identify(prepared.app)
            check(identity.manifestSHA256 == prepared.manifestSHA256 && identity.signatureValid, "1f the helper gets the installer manifest of the copied bytes, signature valid")
            check(prepared.app.path != source.app.path && !prepared.app.path.hasPrefix(source.dock.path), "1g the helper is handed the private copy, never the loading dock path")
            // The dock can change after the copy: the copy is still the approved bytes.
            try Data("replaced".utf8).write(to: source.app.appendingPathComponent("Contents/Resources-late.txt"))
            check((try? BundleTreeHash.sha256(prepared.app)) == release.bundleTreeSHA256, "1h a later dock change doesn't touch the private copy")
            check(StagingReleaseCopy.dockChange(release) == "The app in the loading dock changed after this window opened.", "1i ...but the last look before quitting sees it and stops")
        }

        // 2. A corrupted B: never offered; corrupted after the window showed it: refused, nothing kept.
        do {
            let (source, release) = try dock()
            let exe = source.app.appendingPathComponent("Contents/MacOS/Silkwire")
            var bytes = try Data(contentsOf: exe); bytes[bytes.count / 2] ^= 0xFF; try bytes.write(to: exe)
            if case .couldNotVerify = source.check(running: older) { check(true, "2a a corrupted copy of B is never offered (Couldn't verify)") }
            else { check(false, "2a a corrupted copy of B is never offered (Couldn't verify)") }
            check(UpdateSource(dock: source.dock).recheck(release) == .couldNotVerify("The app in the loading dock changed after it was checked."), "2b Update & Restart's own look refuses it before delivery")
            let folder = base.appendingPathComponent("copies-2", isDirectory: true)
            var refusal: String?
            do { _ = try StagingReleaseCopy.prepare(release, in: folder) } catch { refusal = error.localizedDescription }
            check(refusal == "The app in the loading dock changed after this window opened.", "2c delivery refuses it too: \(refusal ?? "no refusal")")
            check(children(folder).isEmpty, "2d nothing is copied for a refused build")
        }

        // 3. Any change to the dock after the window read it stops the job.
        do {
            let (source, release) = try dock()
            // An edit that still approves the very same checksum: the window's recheck lets it through,
            // delivery doesn't.
            let original = try Data(contentsOf: source.record)
            try (original + Data("Note added after the window opened.\n".utf8)).write(to: source.record)
            check(UpdateSource(dock: source.dock).recheck(release) == .stillApproved, "3a (the window's recheck alone would allow a reworded record)")
            let folder = base.appendingPathComponent("copies-3", isDirectory: true)
            var refusal: String?
            do { _ = try StagingReleaseCopy.prepare(release, in: folder) } catch { refusal = error.localizedDescription }
            check(refusal == "The loading dock's approval record changed after this window opened.", "3b a changed record stops delivery: \(refusal ?? "no refusal")")
            check(children(folder).isEmpty, "3c nothing copied")
            try original.write(to: source.record)
            check(StagingReleaseCopy.dockChange(release) == nil, "3d putting the exact bytes back is the same dock again")
            try Data("- Something else\n".utf8).write(to: source.dock.appendingPathComponent(ReleaseNotes.fileName))
            check(StagingReleaseCopy.dockChange(release) == "The loading dock's release notes changed after this window opened.", "3e changed release notes stop delivery")
            try files.removeItem(at: source.record)
            check(StagingReleaseCopy.dockChange(release) == "The loading dock's WHATS-HERE.txt can't be read now.", "3f a missing record stops delivery")
        }
        do {
            // A different approved build promoted in place: never substituted.
            let (source, release) = try dock()
            try files.removeItem(at: source.app)
            try makeApp(source.app, built: "2026-12-04T12:00:00Z")
            try Data(record(try BundleTreeHash.sha256(source.app), built: "2026-12-04T12:00:00Z", notes: nil).utf8).write(to: source.record)
            check(UpdateSource(dock: source.dock).recheck(release) == .replaced, "3g a newly promoted build: the window says it was replaced")
            let folder = base.appendingPathComponent("copies-3g", isDirectory: true)
            var refusal: String?
            do { _ = try StagingReleaseCopy.prepare(release, in: folder) } catch { refusal = error.localizedDescription }
            check(refusal == "The loading dock's approval record changed after this window opened." && children(folder).isEmpty, "3h ...and delivery won't install it in place of the shown one")
        }

        // 4. The running app isn't the copy in Applications: refuses before copying anything.
        do {
            let (_, release) = try dock()
            let library = base.appendingPathComponent("library-4", isDirectory: true)
            try files.createDirectory(at: library, withIntermediateDirectories: true)
            let env = WorkspaceEnvironment(staging: true, library: library)
            let store = ConversationStore(directory: library, environment: env, workspaceSandbox: env, sqlite: false)
            defer { store.shutdown() }
            let applications = base.appendingPathComponent("Applications-4", isDirectory: true)
            let folder = base.appendingPathComponent("copies-4", isDirectory: true)
            let delivery = StagingUpdateDelivery(store: store, installer: StagingInstaller(applications: applications, library: library), folder: folder)
            var events: [UpdateDeliveryEvent] = [], refusal: String?
            do { try await delivery.install(release) { events.append($0) } } catch { refusal = error.localizedDescription }
            check(refusal == "This copy of Silkwire Staging isn't the one in Applications, so it can't update itself.", "4a a copy outside Applications refuses: \(refusal ?? "no refusal")")
            check(events.isEmpty && !files.fileExists(atPath: folder.path) && !files.fileExists(atPath: applications.path), "4b no events, no copy, nothing in Applications")
            check(!delivery.isSimulated, "4c real delivery is not labelled simulated")
        }

        // 5. After the restart: one report, with the installer's backup, and the copies are gone.
        do {
            let folder = base.appendingPathComponent("copies-5", isDirectory: true)
            let applications = base.appendingPathComponent("Applications-5", isDirectory: true)
            let library = base.appendingPathComponent("library-5", isDirectory: true)
            try files.createDirectory(at: library, withIntermediateDirectories: true)
            let installer = StagingInstaller(applications: applications, library: library)
            let copy = folder.appendingPathComponent("A1/Silkwire Staging.app")
            try files.createDirectory(at: copy, withIntermediateDirectories: true)
            let started = Date(timeIntervalSinceNow: -60)
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            let sumB = String(repeating: "b", count: 64)
            try encoder.encode(StagingReleaseCopy.Pending(bundleTreeSHA256: sumB, version: "2026.12.04.050000", copyPath: copy.path, startedAt: started))
                .write(to: folder.appendingPathComponent("A1/" + StagingReleaseCopy.pendingName))
            try files.createDirectory(at: folder.appendingPathComponent("stale"), withIntermediateDirectories: true)
            let point = installer.backups.appendingPathComponent("point-1")
            try files.createDirectory(at: point, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: point.appendingPathComponent("RecoveryPoint.json"))
            try files.createDirectory(at: installer.receipts, withIntermediateDirectories: true)
            let at = ISO8601DateFormatter().string(from: Date())
            let receipt: [String: Any] = ["action": "install", "candidate": ["path": copy.path], "recoveryPoint": point.path, "at": at]
            try JSONSerialization.data(withJSONObject: receipt).write(to: installer.receipts.appendingPathComponent("2026-12-04T05-00-00Z-aaaa.json"))
            let other: [String: Any] = ["action": "install", "candidate": ["path": "/elsewhere/Silkwire Staging.app"], "recoveryPoint": point.path, "at": at]
            try JSONSerialization.data(withJSONObject: other).write(to: installer.receipts.appendingPathComponent("2026-12-04T05-00-01Z-bbbb.json"))
            let env = WorkspaceEnvironment(staging: true, library: library)
            let store = ConversationStore(directory: library, environment: env, workspaceSandbox: env, sqlite: false)
            defer { store.shutdown() }
            let delivery = StagingUpdateDelivery(store: store, installer: installer, folder: folder)
            let report = delivery.takeRestartReport()
            if case .verified? = report?.backup { check(true, "5a the report finds the installer's receipt for this copy: backup verified") }
            else { check(false, "5a the report finds the installer's receipt for this copy: backup verified (got \(String(describing: report)))") }
            check(report?.bundleTreeSHA256 == sumB && report?.version == "2026.12.04.050000", "5b it names the approved checksum and version")
            check(children(folder).isEmpty, "5c every private copy is removed after the restart")
            check(delivery.takeRestartReport() == nil, "5d the report is given once")
            let running = RunningBuild(bundleID: staging, revision: revision, builtAt: Date(), treeSHA256: sumB)
            let note = UpdateRestartNote.make(report!, running: running)
            check(note.tookEffect && note.headline.hasPrefix("Updated to") && note.backupOK, "5e running the approved bytes: \(note.headline) · \(note.backup)")
            var stillA = running; stillA.treeSHA256 = String(repeating: "a", count: 64)
            check(!UpdateRestartNote.make(report!, running: stillA).tookEffect, "5f still running A after a failed install: the note says it didn't take")
            // No receipt (the installer stopped before it backed up): not made.
            try files.createDirectory(at: folder.appendingPathComponent("A2"), withIntermediateDirectories: true)
            try encoder.encode(StagingReleaseCopy.Pending(bundleTreeSHA256: sumB, version: "v", copyPath: "/nowhere/Silkwire Staging.app", startedAt: Date()))
                .write(to: folder.appendingPathComponent("A2/" + StagingReleaseCopy.pendingName))
            check(delivery.takeRestartReport()?.backup == .notMade, "5g no receipt for the copy: no backup claimed")
        }

        print("UpdateOnlyDeliveryTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
