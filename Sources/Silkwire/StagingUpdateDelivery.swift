import AppKit
import CryptoKit
import Foundation

// Update only 1 (CC1, Jason Dec 4): Update & Restart → the existing Staging installer, the same
// helper Advanced › Choose app… runs (silkwire-staging-installer after-exit-install), with its
// blocker check, exclusive lane, matched app-and-library backup and byte checks unchanged.
//
// What this adds is only the connection, and it installs exactly the build the window showed:
//   1. The loading dock must still be exactly what the window read: the same WHATS-HERE.txt bytes,
//      the same release notes, and the app beside it still hashing to the approved checksum.
//      Any change stops the job before anything runs.
//   2. The approved app is copied into a private folder, and the COPY is hashed. Only a copy whose
//      bundle tree SHA-256 equals the one the window approved goes on, and the installer is handed
//      that copy, with the manifest of those same bytes. The installer refuses the copy if it
//      changes afterwards, and checks the installed bytes against that manifest.
//   3. Running work is waited for, as Choose app…'s Wait does. Anything that needs a decision
//      (a stopped or stranded job) stops here and points to Choose app…, which can settle it.
//   4. Once the installer holds the lane, the dock is looked at once more before Staging saves
//      and quits. A change there stops the job and Staging stays open.
// After the restart, the new app compares its own checksum with the approved one (restart note).

/// The loading-dock side of delivery: what must still hold, and the private verified copy.
enum StagingReleaseCopy {
    /// One prepared release: a private copy whose bytes have the approved checksum.
    struct Prepared: Sendable {
        var folder: URL
        var app: URL { folder.appendingPathComponent(UpdateSource.appName) }
        /// The installer's own identity of the copy (its manifest is what the helper checks).
        var manifestSHA256: String
    }
    /// Written next to the copy just before Staging quits, read once by the app that opens next.
    struct Pending: Codable, Equatable {
        var bundleTreeSHA256: String
        var version: String
        var copyPath: String
        var startedAt: Date
    }
    static let pendingName = "pending-update.json"

    /// `~/Library/Caches/app.silkwire.staging/Update Copies`: outside the library (which is backed
    /// up and swapped) and outside the backups folder (whose app folders read as backups).
    static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/app.silkwire.staging/Update Copies", isDirectory: true)
    }

    /// Nil when the dock is still exactly what the window read for `release`; otherwise why not.
    static func dockChange(_ release: VerifiedRelease) -> String? {
        guard let data = FileManager.default.contents(atPath: release.recordURL.path) else {
            return "The loading dock's \(UpdateSource.recordName) can't be read now."
        }
        guard BundleTreeHash.hex(SHA256.hash(data: data)) == release.recordSHA256 else {
            return "The loading dock's approval record changed after this window opened."
        }
        let notes = ReleaseNotes.read(release.recordURL.deletingLastPathComponent(), record: PromotionRecord.parse(data))
        guard notes.notes == release.notes, notes.status == release.notesStatus else {
            return "The loading dock's release notes changed after this window opened."
        }
        guard (try? BundleTreeHash.sha256(release.appURL)) == release.bundleTreeSHA256 else {
            return "The app in the loading dock changed after this window opened."
        }
        return nil
    }

    /// Checks the dock, copies the approved app into a new private folder under `folder`, and
    /// hashes the copy. Throws, leaving nothing behind, unless the copy is the approved bundle.
    static func prepare(_ release: VerifiedRelease, in folder: URL) throws -> Prepared {
        if let change = dockChange(release) { throw nativeFailure(change) }
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let mine = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: mine, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let copy = mine.appendingPathComponent(UpdateSource.appName)
            do { try files.copyItem(at: release.appURL, to: copy) }
            catch { throw nativeFailure("Couldn't copy the approved build out of the loading dock.") }
            let found: String
            do { found = try BundleTreeHash.sha256(copy) }
            catch let error as BundleTreeHash.Unverifiable { throw nativeFailure("The copied build can't be checked: " + error.reason) }
            guard found == release.bundleTreeSHA256 else {
                throw nativeFailure("The copied build isn't the approved one (checksum \(found.prefix(12))…, approved \(release.bundleTreeSHA256.prefix(12))…).")
            }
            let identity = try StagingInstaller.identify(copy)
            guard identity.signatureValid else { throw nativeFailure("The approved build's code signature doesn't verify.") }
            guard identity.revision == release.revision else { throw nativeFailure("The copied build names a different commit than the approved one.") }
            return Prepared(folder: mine, manifestSHA256: identity.manifestSHA256)
        } catch {
            try? files.removeItem(at: mine)
            throw error
        }
    }

    /// Reads and removes every private copy left by an earlier update. Returns the newest report.
    static func takePending(in folder: URL) -> Pending? {
        let files = FileManager.default
        guard let entries = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var newest: Pending?
        for entry in entries {
            if let data = files.contents(atPath: entry.appendingPathComponent(pendingName).path),
               let pending = try? decoder.decode(Pending.self, from: data), pending.startedAt > (newest?.startedAt ?? .distantPast) {
                newest = pending
            }
            try? files.removeItem(at: entry)
        }
        return newest
    }
}

/// Real delivery for Staging: Update & Restart runs the existing installer on the release shown.
@MainActor final class StagingUpdateDelivery: UpdateDelivery {
    let isSimulated = false
    private weak var store: ConversationStore?
    private let installer: StagingInstaller
    private let folder: URL
    private var lane: StagingInstallLane { .application }

    init(store: ConversationStore, installer: StagingInstaller = StagingInstaller(), folder: URL = StagingReleaseCopy.defaultFolder) {
        self.store = store; self.installer = installer; self.folder = folder
    }

    func install(_ release: VerifiedRelease, events: @escaping @MainActor (UpdateDeliveryEvent) -> Void) async throws {
        guard let store, store.environment.staging, !store.environment.agentTest else { throw nativeFailure("Updates can't be installed from this window in this app.") }
        guard installer.isInstalledCopy(Bundle.main.bundleURL) else {
            throw nativeFailure("This copy of Silkwire Staging isn't the one in Applications, so it can't update itself.")
        }
        // 1–2. The dock is unchanged and the private copy has the approved checksum.
        let folder = folder
        let prepared = try await Task.detached(priority: .userInitiated) { try StagingReleaseCopy.prepare(release, in: folder) }.value
        let discard = { try? FileManager.default.removeItem(at: prepared.folder) }
        // 3. The same check Choose app… runs first. Running work is waited for; anything else
        //    needs a decision only Choose app…'s panel offers.
        let blockers: [UpdateBlocker]
        do { blockers = try await HostRegistryLock.$deadline.withValue(RegistryLockDeadline()) { try await StagingUpdateGate.blockers(lane) } }
        catch { discard(); throw nativeFailure("Silkwire couldn't check its running work. " + StagingInstallLane.describe(error)) }
        let unsettled = blockers.filter { $0.state != .running }
        guard unsettled.isEmpty else {
            discard()
            throw nativeFailure("Something from earlier work needs a decision first (" + unsettled.map(\.title).joined(separator: "; ") + "). Open Advanced › Choose app… to see it.")
        }
        if !blockers.isEmpty { events(.waiting(task: blockers.map(\.title).joined(separator: ", "))) }

        // The copy's own helper, as Choose app… runs the chosen build's helper. It waits for this
        // app to exit, backs up the app and library together, and installs only these bytes.
        let helper = prepared.app.appendingPathComponent("Contents/Helpers/silkwire-staging-installer")
        guard FileManager.default.isExecutableFile(atPath: helper.path), StagingInstallView.helperKnowsChecks(helper) else {
            discard(); throw nativeFailure("This build has no update helper that can install from this window.")
        }
        let operation = UUID()
        let job = Process(); job.executableURL = helper
        job.arguments = ["after-exit-install", String(getpid()), prepared.app.path, prepared.manifestSHA256, "--exclusive-operation", operation.uuidString, "--checked"]
        do { try job.run() } catch { discard(); throw nativeFailure("The update helper couldn't start: " + error.localizedDescription) }
        let stop = { (why: String) -> Error in StagingHandoff.clear(operation); if job.isRunning { job.terminate() }; discard(); return nativeFailure(why) }

        // Wait until the helper holds the exclusive lane: every running job has finished and none can start.
        while true {
            if !job.isRunning { discard(); throw nativeFailure("The update helper stopped before it could start (exit \(job.terminationStatus)).") }
            if let state = try? await lane.coordinator.admissionState() {
                if state.exclusiveHeld?.operationID == operation { break }
                if StagingInstallLane.waitingText(state, for: operation, action: "update") != nil { events(.waiting(task: Self.task(blockers))) }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        // 4. Last look at the dock before Staging saves and quits.
        if let change = await Task.detached(priority: .userInitiated, operation: { StagingReleaseCopy.dockChange(release) }).value { throw stop(change) }
        let pending = StagingReleaseCopy.Pending(bundleTreeSHA256: release.bundleTreeSHA256, version: release.version, copyPath: prepared.app.path, startedAt: Date())
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let pendingURL = prepared.folder.appendingPathComponent(StagingReleaseCopy.pendingName)
        guard (try? encoder.encode(pending).write(to: pendingURL, options: .atomic)) != nil else { throw stop("Couldn't record the update before restarting.") }
        // Say we're leaving before saving, so a helper that stops now can reopen us; if it has
        // already gone, stay open: nobody would be left to finish this (as Choose app… does).
        guard StagingHandoff.acknowledge(operation), job.isRunning else { throw stop("The update stopped before Staging closed.") }
        events(.step(.closing, fraction: nil, detail: nil))
        store.composerFlush?(); store.shutdown()
        guard store.storageError == nil else {
            StagingHandoff.revoke(operation); job.terminate(); discard()
            throw nativeFailure((store.storageError ?? "Could not save Staging.") + " The update was cancelled.")
        }
        await StagingQuit.quit { store.stagingInstallPresented = false }
    }

    /// Names the running work for "Waiting for … to finish".
    private static func task(_ blockers: [UpdateBlocker]) -> String {
        blockers.isEmpty ? "running Silkwire work" : blockers.map(\.title).joined(separator: ", ")
    }

    /// Rolling back stays in Advanced › Choose app… for now: it lists app-and-library backups there.
    func rollbackPoints() async throws -> [UpdateRollbackPoint] { [] }
    func rollBack(to point: UpdateRollbackPoint, events: @escaping @MainActor (UpdateDeliveryEvent) -> Void) async throws {
        throw nativeFailure("Roll back from Advanced › Choose app….")
    }

    /// After the restart: what was approved, and whether the installer made its backup.
    func takeRestartReport() -> UpdateRestartReport? {
        guard let pending = StagingReleaseCopy.takePending(in: folder) else { return nil }
        let receipt = Self.receipt(in: installer.receipts, forCopy: pending.copyPath, since: pending.startedAt)
        let backup: UpdateRestartReport.Backup
        if let receipt, let point = receipt["recoveryPoint"] as? String,
           FileManager.default.fileExists(atPath: URL(fileURLWithPath: point).appendingPathComponent("RecoveryPoint.json").path) {
            backup = .verified(savedAt: (receipt["at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? pending.startedAt)
        } else {
            backup = .notMade
        }
        return UpdateRestartReport(bundleTreeSHA256: pending.bundleTreeSHA256, version: pending.version, backup: backup)
    }

    /// The installer's receipt for the install of `copy`, if it wrote one.
    static func receipt(in receipts: URL, forCopy copy: String, since: Date) -> [String: Any]? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: receipts.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted(by: >).lazy.compactMap { name -> [String: Any]? in
            guard let data = FileManager.default.contents(atPath: receipts.appendingPathComponent(name).path),
                  let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  value["action"] as? String == "install",
                  (value["candidate"] as? [String: Any])?["path"] as? String == copy,
                  let at = (value["at"] as? String).flatMap({ ISO8601DateFormatter().date(from: $0) }), at >= since.addingTimeInterval(-1) else { return nil }
            return value
        }.first
    }
}
