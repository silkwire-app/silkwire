import Foundation

/// Exercise the additive exact-head receipt field with actual sandboxed shell
/// commands in a disposable Git source. No provider, app install or live ledger.
@main struct FeatureReceiptTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = try NativeTemporaryDirectory.createWorkspace()
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("synthetic source\n".utf8).write(to: source.appendingPathComponent("sample.txt"))
        let env = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"]
        for args in [["init"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", "Synthetic source"]] {
            let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: args, directory: source, environment: env)
            guard result.exitCode == 0 else { throw nativeFailure("Synthetic Git source failed") }
        }
        let sourceHead = try await NativeProcess.run(executable: "/usr/bin/git", arguments: ["rev-parse", "HEAD"], directory: source, environment: env).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        var latest: [String: Any] = [:]
        let engine = NativeBuilder(onReceipt: { latest = $0 }, storageRoot: root.appendingPathComponent("runs"), ownership: HostOwnershipDefault.coordinator)
        _ = try await engine.beginTrusted(source: source, task: "Synthetic exact-head evidence", owner: "codex")
        let checkpoint = try await engine.trustedOperation(["action": "checkpoint", "summary": "Synthetic check"])
        guard let head = checkpoint["headCommit"] as? String else { throw nativeFailure("No checkpoint") }
        let result = try await engine.trustedOperation(["action": "run", "checks": [["name": "build", "command": "printf 'build fixture\\n'"], ["name": "test", "command": "printf 'test fixture\\n'"]]])
        let steps = latest["steps"] as? [[String: Any]] ?? []
        guard result["ok"] as? Bool == true, steps.count == 2, steps.allSatisfy({ $0["verifiedHead"] as? String == head && $0["status"] as? String == "passed" }) else { throw nativeFailure("Clean commands did not retain exact head: \(steps)") }
        print("PASS actual named build/test checks record the clean candidate head before and after")
        _ = try await engine.trustedOperation(["action": "run", "checks": [["name": "test", "command": "printf dirty > sample.txt"]]])
        guard (latest["steps"] as? [[String: Any]])?.last?["verifiedHead"] == nil else { throw nativeFailure("Dirty command received an exact-head stamp") }
        print("PASS a command that changes source cannot acquire verifiedHead even with exit zero")
        _ = try await engine.finishTrusted(summary: "Synthetic receipt field test complete")
        guard try String(contentsOf: source.appendingPathComponent("sample.txt"), encoding: .utf8) == "synthetic source\n" else { throw nativeFailure("Original fixture source changed") }
        print("PASS original fixture source is unchanged")
        let verify = NativeBuilder(onReceipt: { latest = $0 }, storageRoot: root.appendingPathComponent("verify-runs"), ownership: HostOwnershipDefault.coordinator)
        await verify.start(source: source, task: "Synthetic background-style verification", build: "printf build", test: "printf test", edit: false)
        let checks = latest["steps"] as? [[String: Any]] ?? []
        guard checks.count == 2, checks.allSatisfy({ $0["verifiedHead"] as? String == sourceHead && ($0["exitCode"] as? NSNumber)?.intValue == 0 }) else { throw nativeFailure("Verify mode checks lack the original source head") }
        print("PASS verify-mode Builder receipts also retain exact-head build/test checks")
        func git(_ args: [String]) async throws -> String {
            let run = try await NativeProcess.run(executable: "/usr/bin/git", arguments: args, directory: source, environment: env)
            guard run.exitCode == 0 else { throw nativeFailure("Fixture Git failed: " + run.stderr) }
            return run.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try Data("outside delivery line\n".utf8).write(to: source.appendingPathComponent("sample.txt"))
        _ = try await git(["add", "."])
        _ = try await git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", "Outside delivery"])
        let outsideHead = try await git(["rev-parse", "HEAD"])
        let drops = root.appendingPathComponent("drops")
        try FileManager.default.createDirectory(at: drops, withIntermediateDirectories: true)
        let bundle = drops.appendingPathComponent("outside.bundle")
        _ = try await git(["bundle", "create", bundle.path, "HEAD"])
        let intake = try FeatureDeliveryIntake.inspect(bundle)
        guard intake.revision == outsideHead, intake.sha256 == NativeScopedRoot.sha256(try Data(contentsOf: bundle)) else {
            throw nativeFailure("Bundle intake did not retain exact bytes and advertised revision")
        }
        let room = UUID(), library = root.appendingPathComponent("library")
        let storage = library.appendingPathComponent("outside-rooms/" + room.uuidString)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let trusted = NativeTrustedWorkspaces(storage: storage, sandbox: .init(staging: true, library: library),
                                             ownership: HostOwnershipDefault.coordinator, conversationID: room,
                                             receipt: { _, receipt in latest = receipt })
        try trusted.configure(grants: [.init(id: "drops", name: "Outside fixtures", root: drops)], trustedIDs: ["drops"])
        _ = try await trusted.perform(["action": "begin", "folderId": "drops", "bundle": intake.filename,
                                       "revision": intake.revision, "sha256": intake.sha256, "reviewBase": sourceHead],
                                      agent: "codex", task: "Inspect immutable outside delivery")
        _ = try await trusted.perform(["action": "checkpoint", "summary": "Pin imported head"], agent: "codex", task: "Inspect")
        _ = try await trusted.perform(["action": "run", "checks": [["name":"build","command":"test -f sample.txt"],
                                                                   ["name":"test","command":"grep -q delivery sample.txt"]]], agent: "codex", task: "Inspect")
        _ = try await trusted.perform(["action": "finish", "summary": "Review exact outside head"], agent: "codex", task: "Inspect")
        guard let workspaceID = latest["id"] as? String,
              let receipt = NativeTrustedWorkspaces.savedReceipt(storage: storage, id: workspaceID)?.receipt,
              let imported = receipt["bundleImport"] as? [String: String],
              let transfer = receipt["transfer"] as? [String: Any],
              let diff = receipt["diff"] as? String, diff.contains("+outside delivery line"),
              receipt["baseCommit"] as? String == outsideHead, imported["sha256"] == intake.sha256,
              transfer["baseCommit"] as? String == sourceHead, transfer["headCommit"] as? String == outsideHead else {
            throw nativeFailure("Outside verification lacks the exact imported head/hash or its review comparison: " + (latest["message"] as? String ?? "no receipt"))
        }
        try FeatureRules.passingChecks(receipt, head: outsideHead)
        let ledger = WorkspaceReviewLedger(root: storage.appendingPathComponent("Reviews"))
        let hash = NativeScopedRoot.sha256(Data(diff.utf8))
        ledger.read(agent: "claude", id: workspaceID, page: ["diffSha256": hash, "startLine": 1, "lines": diff.components(separatedBy: "\n")])
        _ = try ledger.record(agent: "claude", saved: receipt, head: outsideHead, hash: hash, decision: "approved", summary: "Reviewed the entire fixture diff.")
        guard (try ledger.approved(receipt))["headCommit"] as? String == outsideHead else { throw nativeFailure("Independent approval missing") }
        print("PASS actual granted bundle import, immutable exact-head checks, durable receipt, full comparison diff and independent ledger approval")
        print("FeatureReceiptTests: 5 checks, 0 failures; Fixture commands validate bookkeeping without building an application.")
    }
}
