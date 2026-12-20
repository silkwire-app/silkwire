import Foundation
import Darwin

private typealias Ownership = PhysicalWorkOwnership

// A hold from before the current boot cannot have live processes. These checks use
// synthetic registries in a temporary folder, never the real Host Ownership ledger.
@main struct BootHoldReleaseTests {
    static func check(_ value: Bool, _ label: String) {
        guard value else { fatalError("FAIL: " + label) }
        print("PASS: " + label)
    }
    private static func makeRegistry(_ root: URL, _ name: String, capacity: Int) throws -> (Ownership, URL) {
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return (try Ownership(directory: directory, capacity: capacity), directory)
    }
    static func workspace(_ root: URL, _ name: String) throws -> URL {
        let url = root.appendingPathComponent("workspaces/" + name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private static func owner(_ kind: Ownership.Kind = .foregroundBuild) -> Ownership.Owner { .init(conversationID: UUID(), kind: kind) }

    // Rewrites the first record the way an older build, or another process, left it.
    static func editFirstRecord(_ directory: URL, _ change: (inout [String: Any]) -> Void) throws {
        let file = directory.appendingPathComponent("ownership.json")
        var ledger = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        var records = ledger["records"] as! [[String: Any]]
        change(&records[0])
        ledger["records"] = records
        let data = try JSONSerialization.data(withJSONObject: ledger)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0); try handle.write(contentsOf: data); try handle.close()
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-boot-holds-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        guard let boot = Ownership.currentBoot else { fatalError("FAIL: this Mac must report a boot identity") }
        check(!boot.session.isEmpty, "the current boot is identified")
        // Asked of the system by a separate process, so a per-launch ID or the wrong key fails here.
        let sysctl = Process(), pipe = Pipe()
        sysctl.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl"); sysctl.arguments = ["-n", "kern.bootsessionuuid"]; sysctl.standardOutput = pipe
        try sysctl.run()
        let reported = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        sysctl.waitUntilExit()
        check(reported == boot.session, "the boot ID is the one macOS reports for this boot")
        let later = Ownership.BootIdentity(session: UUID().uuidString)
        let nextBootForInstall = Ownership.BootIdentity(session: UUID().uuidString)
        // Simulates a record saved by a build older than work-notes.json.
        func forgetNotes(_ directory: URL) throws { try FileManager.default.removeItem(at: directory.appendingPathComponent("work-notes.json")) }

        // Work from this boot stays held, whatever its phase.
        let (same, _) = try makeRegistry(root, "same-boot", capacity: 2)
        let live = try same.reserve(workspace: workspace(root, "live"), owner: owner(), operationID: UUID())
        try same.beginExecution(live)
        let stuck = try same.reserve(workspace: workspace(root, "stuck"), owner: owner(), operationID: UUID())
        try same.beginExecution(stuck)
        try same.markUncertain(stuck, evidence: "No exit witness.")
        check(try same.snapshot().allSatisfy { try same.bootStamp($0.operationID) == boot.session }, "new work records the boot it started in")
        check(try same.releaseHoldsFromEarlierBoots(boot).isEmpty, "nothing from the current boot is released")
        check(try same.snapshot().filter(\.holdsResources).count == 2, "running and uncertain work from this boot stay held")

        // After a restart, an earlier hold is freed without rewriting its outcome.
        let operation = UUID()
        let (restarted, _) = try makeRegistry(root, "restarted", capacity: 1)
        let path = try workspace(root, "old")
        let old = try restarted.reserve(workspace: path, owner: owner(), operationID: operation)
        try restarted.beginExecution(old)
        try restarted.markUncertain(old, evidence: "Last survivors: helper.")
        do { _ = try restarted.reserve(workspace: try workspace(root, "blocked"), owner: owner(), operationID: UUID()); check(false, "a full registry refuses new work") }
        catch { check(error as? Ownership.Failure == .limitReached, "a full registry refuses new work") }
        check(try restarted.releaseHoldsFromEarlierBoots(later).count == 1, "a hold from an earlier boot is released")
        let record = try restarted.snapshot().first { $0.operationID == operation }!
        check(record.phase == .abandoned, "released work is abandoned, never marked finished")
        check(record.evidence?.contains("nothing was rerun") == true && record.evidence?.contains("Last survivors: helper.") == true, "the record says why and keeps its earlier evidence")
        check(try restarted.releaseHoldsFromEarlierBoots(later).isEmpty, "a second sweep changes nothing")
        let next = try restarted.reserve(workspace: try workspace(root, "next"), owner: owner(), operationID: UUID())
        check(try restarted.snapshot().filter(\.holdsResources).count == 1, "the freed slot admits new work")
        try restarted.beginExecution(next)
        try restarted.finishAfterPhysicalExit(next, evidence: "Exited.")
        do { _ = try restarted.reserve(workspace: path, owner: owner(), operationID: operation); check(false, "a released operation cannot be replayed") }
        catch { check(error as? Ownership.Failure != .limitReached, "a released operation cannot be replayed") }
        do { try restarted.finishAfterPhysicalExit(old, evidence: "Late claim."); check(false, "a stale lease cannot rewrite the outcome") }
        catch { check(try restarted.snapshot().first { $0.operationID == operation }?.phase == .abandoned, "a stale lease cannot rewrite the outcome") }

        // An install from an earlier boot is freed by its owner's recorded boot too (changed in
        // update-holds-1): its file repair is driven by the installer's own progress marker.
        // One saved by an older build (no boot record) is noted now and freed after a restart.
        let (exclusive, exclusiveDirectory) = try makeRegistry(root, "exclusive", capacity: 2)
        guard case .admitted(let install) = try exclusive.reserveExclusive(resource: workspace(root, "install"), owner: owner(.exclusiveOperation), operationID: UUID()) else { fatalError("FAIL: exclusive work was not admitted") }
        try exclusive.beginExecution(install)
        try forgetNotes(exclusiveDirectory)
        check(try exclusive.releaseHoldsFromEarlierBoots(later).isEmpty, "an install hold with no boot record is not freed by this sweep")
        check(try exclusive.workNote(install.operationID)?.seenBoot == later.session, "that sweep notes it as seen in this boot")
        check(try exclusive.releaseHoldsFromEarlierBoots(nextBootForInstall).count == 1, "after a later restart it is freed")
        let (exclusive2, _) = try makeRegistry(root, "exclusive-2", capacity: 2)
        guard case .admitted(let install2) = try exclusive2.reserveExclusive(resource: workspace(root, "install2"), owner: owner(.exclusiveOperation), operationID: UUID()) else { fatalError("FAIL: exclusive work was not admitted") }
        try exclusive2.beginExecution(install2)
        check(try exclusive2.workNote(install2.operationID)?.ownerBoot == boot.session, "a new install records the boot it runs in")
        check(try exclusive2.releaseHoldsFromEarlierBoots(later).count == 1, "an install from an earlier boot is freed by that record")

        // Records from older builds have only a date, and a date proves nothing.
        let (legacy, legacyDirectory) = try makeRegistry(root, "legacy", capacity: 1)
        let legacyID = UUID()
        let legacyLease = try legacy.reserve(workspace: try workspace(root, "legacy"), owner: owner(), operationID: legacyID)
        try legacy.beginExecution(legacyLease)
        try FileManager.default.removeItem(at: legacyDirectory.appendingPathComponent("boot-stamps.json"))
        try forgetNotes(legacyDirectory)
        try editFirstRecord(legacyDirectory) {
            $0["createdAt"] = Date().addingTimeInterval(-365 * 86400).timeIntervalSinceReferenceDate
        }
        let older = try Ownership(directory: legacyDirectory, capacity: 1)
        check(try older.bootStamp(legacyID) == nil, "the fixture reads as an older record")
        check(try older.releaseHoldsFromEarlierBoots(later).isEmpty, "a year-old date alone releases nothing")
        let reopened = try Ownership(directory: legacyDirectory, capacity: 1)
        check(try reopened.bootStamp(legacyID) == later.session && reopened.snapshot()[0].holdsResources, "that sweep durably saves the current boot and keeps the hold")
        // Exactly what an older build does on any call: rewrite the ledger without our fields.
        try editFirstRecord(legacyDirectory) { $0.removeValue(forKey: "bootSession") }
        check(try reopened.bootStamp(legacyID) == later.session, "an older build rewriting the ledger cannot erase the stamp")
        check(try older.releaseHoldsFromEarlierBoots(later).isEmpty, "a sweep in the same boot still releases nothing")
        let nextBoot = Ownership.BootIdentity(session: UUID().uuidString)
        check(try older.releaseHoldsFromEarlierBoots(nextBoot).count == 1, "the first sweep after a later restart releases it")
        check(try older.snapshot()[0].phase == .abandoned, "that record is abandoned, not finished")

        // A saved PID now belongs to someone else. Release must not touch it.
        let bystander = Process()
        bystander.executableURL = URL(fileURLWithPath: "/bin/sleep"); bystander.arguments = ["30"]
        try bystander.run()
        defer { bystander.terminate() }
        let (reused, reusedDirectory) = try makeRegistry(root, "reused-pid", capacity: 1)
        let reusedLease = try reused.reserve(workspace: try workspace(root, "reused"), owner: owner(), operationID: UUID())
        try reused.beginExecution(reusedLease)
        try editFirstRecord(reusedDirectory) { $0["ownerPID"] = Int(bystander.processIdentifier) }
        check(try Ownership(directory: reusedDirectory, capacity: 1).releaseHoldsFromEarlierBoots(later).count == 1, "a hold naming a reused PID is released by boot, not by PID")
        usleep(100_000)
        check(bystander.isRunning && kill(bystander.processIdentifier, 0) == 0, "the unrelated process with that PID is untouched")

        // The app's storage runs the sweep itself, before admission reads the ledger.
        let (wired, wiredDirectory) = try makeRegistry(root, "wired", capacity: HostOwnershipStorage.capacity)
        let wiredID = UUID()
        let wiredLease = try wired.reserve(workspace: try workspace(root, "wired"), owner: owner(), operationID: wiredID)
        try wired.beginExecution(wiredLease)
        try JSONEncoder().encode(["sessions": [wiredID.uuidString: "an-earlier-boot"]]).write(to: wiredDirectory.appendingPathComponent("boot-stamps.json"))
        try forgetNotes(wiredDirectory)
        let storage = HostOwnershipStorage(directory: wiredDirectory)
        check(try await storage.admissionState().held.isEmpty, "opening the app's storage frees a hold from an earlier boot")
        check(try await storage.snapshot()[0].phase == .abandoned, "the app's storage records it as abandoned")

        // A damaged stamp file frees nothing and never blocks new work.
        let (damaged, damagedDirectory) = try makeRegistry(root, "damaged", capacity: 2)
        let kept = try damaged.reserve(workspace: try workspace(root, "damaged"), owner: owner(), operationID: UUID())
        try damaged.beginExecution(kept)
        try Data("not json".utf8).write(to: damagedDirectory.appendingPathComponent("boot-stamps.json"))
        try forgetNotes(damagedDirectory)
        do { _ = try damaged.releaseHoldsFromEarlierBoots(later); check(false, "a damaged stamp file stops the sweep") }
        catch { check(try damaged.snapshot().filter(\.holdsResources).count == 1, "a damaged stamp file stops the sweep and keeps the hold") }
        check((try? damaged.reserve(workspace: try workspace(root, "damaged-next"), owner: owner(), operationID: UUID())) != nil, "a damaged stamp file does not refuse new work")

        // A failed sweep frees nothing, does not stop the app, and tries again on the next use.
        let (retry, retryDirectory) = try makeRegistry(root, "retry", capacity: HostOwnershipStorage.capacity)
        let retryID = UUID()
        let retryLease = try retry.reserve(workspace: try workspace(root, "retry"), owner: owner(), operationID: retryID)
        try retry.beginExecution(retryLease)
        let retryFile = retryDirectory.appendingPathComponent("boot-stamps.json")
        try Data("not json".utf8).write(to: retryFile)
        let retrying = HostOwnershipStorage(directory: retryDirectory)
        check(try await retrying.admissionState().held.count == 1, "a failed sweep keeps the hold and the app still reads the ledger")
        try JSONEncoder().encode(["sessions": [retryID.uuidString: "an-earlier-boot"]]).write(to: retryFile)
        try forgetNotes(retryDirectory)
        check(try await retrying.admissionState().held.isEmpty, "the next use retries the sweep and frees it")

        // Finished work leaves no stamp behind.
        let (tidy, tidyDirectory) = try makeRegistry(root, "tidy", capacity: 2)
        let done = try tidy.reserve(workspace: try workspace(root, "tidy"), owner: owner(), operationID: UUID())
        try tidy.beginExecution(done)
        try tidy.finishAfterPhysicalExit(done, evidence: "Exited.")
        _ = try tidy.releaseHoldsFromEarlierBoots(later)
        check(try JSONDecoder().decode([String: [String: String]].self, from: Data(contentsOf: tidyDirectory.appendingPathComponent("boot-stamps.json")))["sessions"]?.isEmpty == true, "stamps for finished work are removed")

        // The stamps are saved before the ledger. If the ledger save is lost, the retry must
        // still know this work is from an earlier boot, or it costs another Mac restart.
        let (crash, crashDirectory) = try makeRegistry(root, "crash", capacity: 1)
        let crashID = UUID()
        let crashHold = try crash.reserve(workspace: try workspace(root, "crash"), owner: owner(), operationID: crashID)
        try crash.beginExecution(crashHold)
        let crashLedger = crashDirectory.appendingPathComponent("ownership.json")
        let beforeSweep = try Data(contentsOf: crashLedger)
        check(try crash.releaseHoldsFromEarlierBoots(later).count == 1, "a sweep frees the hold before the simulated lost save")
        try beforeSweep.write(to: crashLedger)
        check(try crash.snapshot().first?.holdsResources == true, "the lost save leaves the hold in the ledger")
        check(try crash.releaseHoldsFromEarlierBoots(later).map(\.operationID) == [crashID], "the retry frees it without needing another restart")
        _ = try crash.releaseHoldsFromEarlierBoots(later)
        check(try JSONDecoder().decode([String: [String: String]].self, from: Data(contentsOf: crashDirectory.appendingPathComponent("boot-stamps.json")))["sessions"]?.isEmpty == true, "the freed hold's stamp is tidied by a later sweep")

        // The refusal says it is a saved record and gives a real next step.
        let (full, fullRoot) = try makeRegistry(root, "refusal", capacity: 1)
        let held = try full.reserve(workspace: try workspace(root, "refusal"), owner: owner(), operationID: UUID())
        try full.beginExecution(held)
        try full.markUncertain(held, evidence: "Saved evidence text.")
        let message = HostExecutionCoordinator(directory: fullRoot).privateAdmissionRefusal(try full.admissionState()) ?? ""
        check(message.contains("Saved record, not a live check: Saved evidence text.") && message.contains("after a Mac restart") && message.contains("Interrupted installs recover separately."), "the refusal labels old evidence and gives a next step")
        // A stale hold that is not marked uncertain still gets a true next step.
        let (stale, staleRoot) = try makeRegistry(root, "stale", capacity: 1)
        let staleLease = try stale.reserve(workspace: try workspace(root, "stale"), owner: owner(), operationID: UUID())
        try stale.beginExecution(staleLease)
        let staleText = HostExecutionCoordinator(directory: staleRoot).privateAdmissionRefusal(try stale.admissionState()) ?? ""
        check(staleText.contains("free themselves when Silkwire opens after that restart"), "a full place explains that a restart clears old work")
        print("BootHoldReleaseTests: all checks passed")
    }
}
