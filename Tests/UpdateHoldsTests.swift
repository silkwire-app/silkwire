import Foundation
import AppKit
import Darwin

private typealias Ownership = PhysicalWorkOwnership
private final class Box<T>: @unchecked Sendable { var value: T; init(_ value: T) { self.value = value } }

// update-holds-1: what blocks a Staging update, said plainly before it starts, and only the
// buttons the evidence allows. Synthetic registries in a temporary folder only; never the
// app's Host Ownership registry. Every check runs; the suite exits 1 if any failed.
@main struct UpdateHoldsTests {
    @MainActor static var failures: [String] = []
    @MainActor static func check(_ value: Bool, _ label: String) {
        print((value ? "PASS: " : "FAIL: ") + label)
        if !value { failures.append(label) }
    }
    static func directory(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
    static func editJSON(_ file: URL, _ change: (inout [String: Any]) -> Void) throws {
        var value = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any] ?? [:]
        change(&value)
        let data = try JSONSerialization.data(withJSONObject: value)
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0); try handle.write(contentsOf: data); try handle.close()
    }
    static func editFirstRecord(_ registry: URL, _ change: (inout [String: Any]) -> Void) throws {
        try editJSON(registry.appendingPathComponent("ownership.json")) { ledger in
            var records = ledger["records"] as! [[String: Any]]
            change(&records[0]); ledger["records"] = records
        }
    }
    static func setNote(_ registry: URL, _ operation: UUID, _ change: @escaping (inout [String: Any]) -> Void) throws {
        try editJSON(registry.appendingPathComponent("work-notes.json")) { notes in
            var entries = notes["notes"] as? [String: Any] ?? [:]
            var entry = entries[operation.uuidString] as? [String: Any] ?? [:]
            change(&entry)
            entries[operation.uuidString] = entry; notes["notes"] = entries; notes["version"] = 1
        }
    }
    static func copyFixture(_ name: String, to destination: URL) throws -> URL {
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "Tests/Fixtures/hold-records-6008c72/" + name), to: destination)
        chmod(destination.path, 0o700)
        for file in try FileManager.default.contentsOfDirectory(atPath: destination.path) { chmod(destination.appendingPathComponent(file).path, 0o600) }
        return destination
    }
    static func contents(_ directory: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) { result[name] = try Data(contentsOf: directory.appendingPathComponent(name)) }
        return result
    }
    static func isRecovery(_ blocker: UpdateBlocker?) -> Bool { if case .needsRecovery = blocker?.state { return true }; return false }
    static func isStopped(_ blocker: UpdateBlocker?) -> Bool { if case .provenStopped = blocker?.state { return true }; return false }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.accessory)
        let root = try directory(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-update-holds-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        guard let boot = Ownership.currentBoot else { fatalError("FAIL: this Mac must report a boot identity") }
        func workspace(_ name: String) throws -> URL { try directory(root.appendingPathComponent("workspaces/" + name)) }
        var processes: [Process] = []
        defer { processes.forEach { if $0.isRunning { $0.terminate() } } }
        func admit(_ coordinator: HostExecutionCoordinator, _ name: String, kind: Ownership.Kind = .backgroundJob) async throws -> HostExecutionAdmission {
            let path = try workspace(name)
            return try await coordinator.admit(operationID: UUID(), conversationID: UUID(), kind: kind,
                authorize: { .init(executionRoot: path, conflictRoot: path) }, mayOperate: { true }, wait: false)
        }

        // 1. A real running Silkwire job blocks, named by owner and task, with Wait or Stop.
        let liveURL = try directory(root.appendingPathComponent("live"))
        let live = HostExecutionCoordinator(directory: liveURL)
        let job = try await admit(live, "grok-diagnostic")
        await live.label(job.operationID, who: "Claude", what: "Grok diagnostic")
        let found = try await UpdateBlockerCheck.inspect(live.storage)
        check(found.count == 1 && found.first?.state == .running, "a running Silkwire job is a blocker that is still running")
        check(found.first?.title == "Claude · Grok diagnostic" && found.first?.status == "Still running", "it is named by owner and task: \(found.first?.line ?? "none")")
        check(UpdateBlockerPanel(blockers: found, canStop: true).actions == [.wait, .stopAndContinue], "running work offers Wait or Stop it and continue")
        check(UpdateBlockerPanel(blockers: found, canStop: false).actions == [.wait], "where its owner can't be stopped from, only Wait")
        check(!(UpdateBlockerPanel(blockers: found, canStop: true).actions.contains(.clearAndContinue)), "running work is never offered Clear")

        // 2. The window names each blocker by owner and task before any progress step.
        let feed = StagingUpdateFeed(), window = StagingUpdateWindow(feed: feed)
        window.showBlockers(UpdateBlockerPanel(blockers: found, canStop: false))
        let shown = window.renderedBlockers
        check(shown.contains("Claude · Grok diagnostic — Still running"), "the window names the blocker by owner and task: \(shown)")
        check(!window.isShowingProgress && feed.snapshot.state.step == .waiting, "no progress step is shown while the blockers are")
        check(shown.contains("Wait") && shown.contains("Cancel update") && !shown.contains("Clear and continue"), "its buttons are Wait and Cancel update")
        window.press("Wait")
        check(await window.blockerDecision() == .wait, "Wait is the person's choice")
        window.start()
        check(window.isShowingProgress, "the progress view opens only after the choice")
        window.close()

        // 3. "Stop it and continue" waits for the confirmed exit, not the stop request.
        let stopTimes = Box<[String]>([])
        job.onStop = {
            stopTimes.value.append("stop requested")
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(700))
                stopTimes.value.append("executor exited")
                try? await live.finish(job, exit: .verified(evidence: "fixture: executor exited after Stop"))
            }
        }
        let watcher = Task { @MainActor () -> Bool in
            try? await Task.sleep(for: .milliseconds(300))
            let record = try? await live.storage.snapshot().first { $0.operationID == job.operationID }
            return record?.holdsResources == true && record?.stopRequested == true
        }
        let clock = ContinuousClock(), stopStarted = clock.now
        let outcome = await live.stopAndConfirm(job.operationID)
        let waited = clock.now - stopStarted
        let heldMidway = await watcher.value
        check(heldMidway, "after the stop request the work still holds its place until it exits")
        if case .exited = outcome { check(true, "Stop it and continue returns once the exit is confirmed") } else { check(false, "Stop it and continue returns once the exit is confirmed (\(outcome))") }
        check(waited >= .milliseconds(650) && stopTimes.value == ["stop requested", "executor exited"], "it waited for the executor's exit, not just the stop request (\(waited))")
        check(try await live.storage.snapshot().first { $0.operationID == job.operationID }?.phase == .finished, "and the record is finished when it returns")
        check(try await UpdateBlockerCheck.inspect(live.storage).isEmpty, "nothing blocks after a confirmed stop")

        let stubborn = try await admit(live, "stubborn")
        stubborn.onStop = { }
        let timedOut = await live.stopAndConfirm(stubborn.operationID, patience: .milliseconds(800))
        check(timedOut == .timedOut, "a successful stop request alone is never treated as an exit: \(timedOut)")
        check(try await live.storage.snapshot().first { $0.operationID == stubborn.operationID }?.holdsResources == true, "that work still holds its place")
        try await live.finish(stubborn, exit: .verified(evidence: "fixture: exited"))

        let unproved = try await admit(live, "unproved")
        unproved.onStop = { Task { @MainActor in _ = try? await live.finish(unproved, exit: .unconfirmed(reason: "fixture: no exit witness")) } }
        let unprovedOutcome = await live.stopAndConfirm(unproved.operationID)
        if case .unconfirmed = unprovedOutcome { check(true, "a stop whose exit can't be proved is reported as such") } else { check(false, "a stop whose exit can't be proved is reported as such (\(unprovedOutcome))") }
        let afterUnproved = try await UpdateBlockerCheck.inspect(live.storage)
        check(afterUnproved.count == 1 && isRecovery(afterUnproved.first) && UpdateBlockerPanel(blockers: afterUnproved, canStop: true).actions.isEmpty, "it then needs recovery and offers no button to continue")

        // 4. A worker from an earlier boot, its old PID now an unrelated process: proved stopped,
        //    never looked up, freed automatically and logged.
        let reusedURL = try directory(root.appendingPathComponent("reused"))
        let reused = try Ownership(directory: reusedURL, capacity: HostOwnershipStorage.capacity)
        let reusedLease = try reused.reserve(workspace: workspace("reused"), owner: .init(conversationID: UUID(), kind: .foregroundBuild), operationID: UUID())
        try reused.beginExecution(reusedLease)
        let other = Process(); other.executableURL = URL(fileURLWithPath: "/bin/sleep"); other.arguments = ["60"]; try other.run(); processes.append(other)
        guard case .live(let otherID) = try StagingInstallWorkload.identity(other.processIdentifier) else { fatalError("FAIL: bystander identity") }
        try editFirstRecord(reusedURL) { $0["ownerPID"] = Int(other.processIdentifier); $0["ownerUnique"] = NSNumber(value: otherID.unique) }
        try setNote(reusedURL, reusedLease.operationID) { $0["ownerBoot"] = "an-earlier-boot" }
        let lookedUp = Box(false)
        let reusedVerdict = UpdateBlockerCheck.classify(try reused.holdEvidence(), boot: boot, ownerRunning: { _ in lookedUp.value = true; return true })
        check(isStopped(reusedVerdict.first), "a worker from an earlier boot is proved stopped, though its PID and unique ID now name a live process")
        check(!lookedUp.value, "that process is never looked up")
        check(UpdateBlockerPanel(blockers: reusedVerdict, canStop: true).actions == [.clearAndContinue], "proved-stopped work gets one button: Clear and continue")
        check(try await UpdateBlockerCheck.inspect(HostOwnershipStorage(directory: reusedURL)).isEmpty, "the app's check frees it automatically")
        let log = (try? String(contentsOf: reusedURL.appendingPathComponent(Ownership.clearedLogFile), encoding: .utf8)) ?? ""
        check(log.contains(reusedLease.operationID.uuidString) && log.contains("an-earlier-boot") && log.contains("\"cleared\":\"restart\""), "what was cleared, and why, is logged: \(log.prefix(300))")
        check(other.isRunning, "the unrelated process is untouched")

        // 5. Missing or ambiguous evidence: Needs recovery, with the reason, and no Clear button.
        func held(_ name: String, _ prepare: (URL, UUID) throws -> Void) throws -> [UpdateBlocker] {
            let url = try directory(root.appendingPathComponent(name))
            let registry = try Ownership(directory: url, capacity: HostOwnershipStorage.capacity)
            let lease = try registry.reserve(workspace: workspace(name), owner: .init(conversationID: UUID(), kind: .foregroundBuild), operationID: UUID())
            try registry.beginExecution(lease); try registry.markUncertain(lease, evidence: "No exit witness.")
            try prepare(url, lease.operationID)
            return UpdateBlockerCheck.classify(try registry.holdEvidence(), boot: boot)
        }
        let dead: (inout [String: Any]) -> Void = { $0["ownerPID"] = 999_999; $0["ownerUnique"] = 1 }
        let missing = try held("missing") { url, _ in
            try FileManager.default.removeItem(at: url.appendingPathComponent("boot-stamps.json"))
            try FileManager.default.removeItem(at: url.appendingPathComponent("work-notes.json"))
            try editFirstRecord(url, dead)
        }
        check(isRecovery(missing.first) && missing.first?.reason.contains("without recording which boot") == true, "no boot record at all: Needs recovery, with the reason: \(missing.first?.reason ?? "")")
        let ambiguous = try held("ambiguous") { url, _ in
            try FileManager.default.removeItem(at: url.appendingPathComponent("work-notes.json"))
            try editFirstRecord(url, dead)
        }
        check(isRecovery(ambiguous.first) && ambiguous.first?.restartClears == true, "an older build's stamp naming this boot is ambiguous: Needs recovery, and a restart clears it: \(ambiguous.first?.reason ?? "")")
        let unreadable = try held("unreadable") { url, _ in
            try FileManager.default.removeItem(at: url.appendingPathComponent("boot-stamps.json"))
            try editJSON(url.appendingPathComponent("work-notes.json")) { _ in }
            let handle = try FileHandle(forWritingTo: url.appendingPathComponent("work-notes.json")); try handle.truncate(atOffset: 0); try handle.write(contentsOf: Data("not json".utf8)); try handle.close()
            try editFirstRecord(url, dead)
        }
        check(isRecovery(unreadable.first) && unreadable.first?.restartClears == false && unreadable.first?.reason.contains("can't be read") == true, "an unreadable restart record: Needs recovery, saying a restart won't clear it: \(unreadable.first?.reason ?? "")")
        let ownerGone = try held("owner-gone") { url, _ in try editFirstRecord(url, dead) }
        check(isRecovery(ownerGone.first) && ownerGone.first?.restartClears == true, "work from this boot whose Silkwire process quit without proof: Needs recovery: \(ownerGone.first?.reason ?? "")")
        let noBoot = UpdateBlockerCheck.classify(.init(records: ownerGone.map(\.record), notes: [:], legacyBoots: [:], notesProblem: nil, legacyProblem: nil), boot: nil)
        check(isRecovery(noBoot.first), "with no boot identity at all: Needs recovery")
        for (label, blockers) in [("missing", missing), ("ambiguous", ambiguous), ("unreadable", unreadable), ("owner gone", ownerGone), ("no boot", noBoot)] {
            let panel = UpdateBlockerPanel(blockers: blockers, canStop: true)
            check(panel.actions.isEmpty && panel.footnote != nil, "\(label): no Clear (or any continue) button, and a plain next step")
        }
        let recoveryWindow = StagingUpdateWindow(feed: StagingUpdateFeed())
        recoveryWindow.showBlockers(UpdateBlockerPanel(blockers: ambiguous + missing, canStop: true))
        check(recoveryWindow.renderedBlockers.filter { ["Clear and continue", "Wait", "Stop it and continue", "Cancel update"].contains($0) } == ["Cancel update"], "the window shows only Cancel update for work that needs recovery: \(recoveryWindow.renderedBlockers)")
        recoveryWindow.close()
        // Clear refuses everything that isn't proved.
        let clearURL = try directory(root.appendingPathComponent("clear"))
        let clearRegistry = try Ownership(directory: clearURL, capacity: HostOwnershipStorage.capacity)
        let unclear = try clearRegistry.reserve(workspace: workspace("clear-a"), owner: .init(conversationID: UUID(), kind: .foregroundBuild), operationID: UUID())
        try clearRegistry.beginExecution(unclear)
        let unstarted = try clearRegistry.reserve(workspace: workspace("clear-b"), owner: .init(conversationID: UUID(), kind: .foregroundBuild), operationID: UUID())
        try editJSON(clearURL.appendingPathComponent("ownership.json")) { ledger in
            ledger["records"] = (ledger["records"] as! [[String: Any]]).map { var r = $0; r["ownerPID"] = 999_999; r["ownerUnique"] = 1; return r }
        }
        let clearStorage = HostOwnershipStorage(directory: clearURL)
        let before = try await UpdateBlockerCheck.inspect(clearStorage)
        let unstartedVerdict = before.first { $0.operationID == unstarted.operationID }
        check(isStopped(unstartedVerdict) && isRecovery(before.first { $0.operationID == unclear.operationID }), "a reservation that never started, whose Silkwire process quit, is proved stopped; started work is not")
        let remaining = try await UpdateBlockerCheck.clearProvenStopped(clearStorage)
        check(remaining.map(\.operationID) == [unclear.operationID], "Clear and continue frees only the proved one")
        check(try clearRegistry.snapshot().first { $0.operationID == unclear.operationID }?.phase == .executing, "the unproved hold is left exactly as it was")
        check(((try? String(contentsOf: clearURL.appendingPathComponent(Ownership.clearedLogFile), encoding: .utf8)) ?? "").contains("never started"), "and the cleared one is logged")

        // 6. The final recheck runs inside the lane, and new work can't start between it and the install.
        let laneURL = try directory(root.appendingPathComponent("lane"))
        let laneCoordinator = HostExecutionCoordinator(directory: laneURL)
        let lane = StagingInstallLane(coordinator: laneCoordinator)
        let statuses = Box<[String]>([]), refusals = Box<[String]>([])
        let bodyAt = Box(-1)
        let lateWorkspace = try workspace("late")
        _ = try await lane.run(.install, requester: UUID(), resource: laneURL, status: { statuses.value.append($0) }) { () -> Int in
            bodyAt.value = statuses.value.count
            // Anything trying to start now, between the recheck and the install, is refused.
            do { _ = try Ownership(directory: laneURL, capacity: HostOwnershipStorage.capacity).reserve(workspace: lateWorkspace, owner: .init(conversationID: UUID(), kind: .backgroundJob), operationID: UUID()) }
            catch { refusals.value.append("\(error)") }
            return 1
        }
        let recheck = statuses.value.firstIndex { $0.hasPrefix("Rechecked just before the update") }, running = statuses.value.firstIndex { $0.hasPrefix("Running the Staging install") }
        check(recheck != nil && running != nil && recheck! < running! && running! < max(bodyAt.value, 1), "the last recheck comes after admission and right before the install: \(statuses.value)")
        check(refusals.value == ["exclusiveHeld"], "new work trying to start between the recheck and the install is refused: \(refusals.value)")
        // Work that starts after the window's check is still caught: the lane waits, naming it.
        check(try await UpdateBlockerCheck.inspect(laneCoordinator.storage).isEmpty, "the window's check found nothing")
        let late = try await admit(laneCoordinator, "late-job")
        await laneCoordinator.label(late.operationID, who: "Claude", what: "Grok diagnostic")
        let waits = Box<[String]>([]), lateRan = Box(false)
        let patience = clock.now.advanced(by: .milliseconds(3000))
        do { _ = try await lane.run(.install, requester: UUID(), resource: laneURL, mayOperate: { clock.now < patience }, status: { waits.value.append($0) }) { lateRan.value = true; return 1 } } catch {}
        check(!lateRan.value, "work admitted after the window's check still keeps the install from starting")
        check(waits.value.contains { $0.contains("Claude · Grok diagnostic (still running)") }, "and the wait names it by owner and task: \(waits.value.last ?? "")")
        try await laneCoordinator.finish(late, exit: .verified(evidence: "fixture: exited"))

        // 7. Hold records written by 6008c72 (the installed build), as recreated by its own code.
        let summary = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/hold-records-6008c72/fixture.json"))) as! [String: String]
        let writerBoot = Ownership.BootIdentity(session: summary["writerBoot"]!), restampBoot = Ownership.BootIdentity(session: summary["restampBoot"]!)
        let laterBoot = Ownership.BootIdentity(session: UUID().uuidString)
        let fixtureOperation = UUID(uuidString: summary["operation"]!)!
        let asWritten = try copyFixture("as-written", to: root.appendingPathComponent("fixture-as-written"))
        let untouched = try contents(asWritten)
        let report = UpdateBlockerCheck.readOnlyReport(directory: asWritten, boot: writerBoot)
        check(report.contains("Claude · Private workspace (its name wasn't saved by the older build) — Needs recovery") && report.contains("Read-only check"), "the read-only check names the 6008c72 hold: \(report)")
        check(try contents(asWritten) == untouched, "the read-only check changes no file")
        let fixture = try Ownership(directory: asWritten, capacity: HostOwnershipStorage.capacity)
        let sameBoot = UpdateBlockerCheck.classify(try fixture.holdEvidence(), boot: writerBoot)
        check(isRecovery(sameBoot.first) && sameBoot.first?.restartClears == true && UpdateBlockerPanel(blockers: sameBoot, canStop: true).actions.isEmpty,
              "in the boot 6008c72 wrote it, its stamp can't say when the worker ran: Needs recovery, no Clear; a restart clears it: \(sameBoot.first?.reason ?? "")")
        check(try fixture.releaseHoldsFromEarlierBoots(writerBoot).isEmpty, "the sweep in that boot frees nothing")
        check(isStopped(UpdateBlockerCheck.classify(try fixture.holdEvidence(), boot: laterBoot).first), "after a restart the 6008c72 hold is proved stopped")
        check(try fixture.releaseHoldsFromEarlierBoots(laterBoot).map(\.operationID) == [fixtureOperation], "and the sweep frees it")
        check(((try? String(contentsOf: asWritten.appendingPathComponent(Ownership.clearedLogFile), encoding: .utf8)) ?? "").contains(fixtureOperation.uuidString), "and logs it")
        let restamped = try copyFixture("restamped-after-restart", to: root.appendingPathComponent("fixture-restamped"))
        let restampedRegistry = try Ownership(directory: restamped, capacity: HostOwnershipStorage.capacity)
        let restampedVerdict = UpdateBlockerCheck.classify(try restampedRegistry.holdEvidence(), boot: restampBoot)
        check(isRecovery(restampedVerdict.first), "a 6008c72 hold whose only stamp was written after the restart, with no record of its worker's boot, is not proved: Needs recovery")
        check(try restampedRegistry.releaseHoldsFromEarlierBoots(restampBoot).isEmpty, "it is not freed in that boot")
        check(try restampedRegistry.releaseHoldsFromEarlierBoots(laterBoot).count == 1, "it is freed after the next restart")

        // 7b. A Staging app passes --checked only to a helper whose build knows the check.
        for (name, flag) in [("knows", true), ("older", false)] {
            let contents = try directory(root.appendingPathComponent("\(name).app/Contents/Helpers")).deletingLastPathComponent()
            let info: [String: Any] = flag ? ["SilkwireUpdateBlockerCheck": 1] : ["CFBundleIdentifier": "older"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
            check(StagingInstallView.helperKnowsChecks(contents.appendingPathComponent("Helpers/silkwire-staging-installer")) == flag, "--checked goes only to a helper that knows it (\(name))")
        }

        // 8. Plain words: no internal error code is ever the only explanation.
        for failure: Ownership.Failure in [.invalidInput, .unsafeRegistry, .unavailable, .registryBusy, .configurationMismatch, .workspaceBusy, .limitReached, .operationAlreadyKnown, .invalidLease, .invalidTransition, .exclusiveHeld, .exclusivePending, .io(EIO)] {
            let text = StagingInstallLane.describe(failure)
            check(!text.contains("error ") && !text.contains("Failure") && text.count > 20, "\(failure) reads as: \(text)")
        }

        if failures.isEmpty { print("UpdateHoldsTests: all checks passed") }
        else { print("UpdateHoldsTests: \(failures.count) check(s) failed"); exit(1) }
    }
}
