import Foundation

/// Host-approved command plan for the actual non-UI NativeBuilder path. This is
/// runtime input, never decoded from an agent's request or a saved job as a grant.
struct HostNativeBuildPlan {
    let source: URL
    let build: String
    let test: String
    let edit: Bool
    var command = ""
}

/// Production execution adapter: starts the real isolated Builder engine beneath
/// the runner's inherited physical admission. Plan/permission/evidence providers
/// belong to the application host. No chat identity or observer is captured.
@MainActor final class HostNativeBuilderJobs {
    typealias Plan = (BackgroundWorkContext) async throws -> HostNativeBuildPlan
    typealias VerifyExit = HostExitVerifier
    private let coordinator: HostExecutionCoordinator
    private let storageRoot: URL
    private let plan: Plan
    private let verifyExit: VerifyExit
    private var engines: [UUID: NativeBuilder] = [:]
    private var receipts: [UUID: [String: Any]] = [:]
    init(coordinator: HostExecutionCoordinator, storageRoot: URL,
         plan: @escaping Plan, verifyExit: @escaping VerifyExit) {
        self.coordinator = coordinator; self.storageRoot = storageRoot
        self.plan = plan; self.verifyExit = verifyExit
    }
    func execute(_ context: BackgroundWorkContext) async throws -> BackgroundWorkStep {
        guard context.mayPerformOperation(), HostExecutionScope.admission != nil else { throw BackgroundWorkError.unavailable }
        let approved = try await plan(context)
        guard context.mayPerformOperation() else { throw CancellationError() }
        let id = context.item.id
        guard engines[id] == nil else { throw BackgroundWorkError.busy }
        let engine = NativeBuilder(onReceipt: { [self] in receipts[id] = $0 }, storageRoot: storageRoot,
            ownership: coordinator, conversationID: context.item.scope.conversationID,
            authorizeSource: { [plan, coordinator] source in
                guard context.mayPerformOperation() else { throw CancellationError() }
                let fresh = try await plan(context)
                guard try await coordinator.storage.sameExecutionRoot(fresh.source, source), fresh.build == approved.build, fresh.test == approved.test, fresh.edit == approved.edit, fresh.command == approved.command else { throw HostExecutionCoordinator.Failure.permissionChanged }
                guard context.mayPerformOperation() else { throw CancellationError() }
                return .init(executionRoot: source, conflictRoot: source)
            }, verifyPhysicalExit: verifyExit, jobID: id, expectedSourceRevision: context.item.scope.sourceRevision)
        engines[id] = engine
        await engine.start(source: approved.source, task: context.item.title, build: approved.build, test: approved.test, edit: approved.edit, command: approved.command)
        guard let receipt = receipts[id], receipt["physicalExitUnconfirmed"] as? Bool != true else { throw HostExecutionCoordinator.Failure.physicalExitUnconfirmed }
        guard context.mayPerformOperation() else { throw CancellationError() }
        guard receipt["status"] as? String == "review" else {
            throw BackgroundWorkReportedFailure(note: Self.failureNote(receipt))
        }
        let checkpoint = "Native Builder receipt " + (receipt["id"] as? String ?? "")
        var summary = receipt["message"] as? String ?? "Workspace command completed."
        // The exact app for this job's commit, named before any command output.
        if let worktree = receipt["worktreePath"] as? String, let app = Self.builtApp(in: URL(fileURLWithPath: worktree), revision: context.item.scope.sourceRevision) {
            summary += "\n" + BackgroundJobText.appLead + app.path + " · revision " + context.item.scope.sourceRevision
        }
        for step in receipt["steps"] as? [[String: Any]] ?? [] {
            let name = (step["kind"] as? String ?? "command").capitalized
            summary += "\n\n\(name) exit \(step["exitCode"] ?? "unrecorded")."
            if let output = step["output"] as? String, !output.isEmpty {
                summary += "\n" + limitedUTF16(NativeBuilder.scrub(output), to: 550)
                if output.utf16.count > 550 || step["outputTruncated"] as? Bool == true { summary += "\n(Output shortened. Full evidence is in the Builder receipt.)" }
            }
        }
        return .completed(checkpoint: checkpoint, summary: summary)
    }
    /// The first meaningful line of a failed Builder receipt, in plain words. Tool noise
    /// (xcodebuild/DVT chatter) is skipped so the real reason is what people see.
    static func failureNote(_ receipt: [String: Any]) -> String {
        let status = receipt["status"] as? String ?? "unknown"
        // Tool chatter often shares a line with the real reason; cut it out, then filter.
        let message = (receipt["message"] as? String ?? "").replacingOccurrences(of: #"\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+ xcodebuild\[[^\]]*\][^\n]*"#, with: "", options: .regularExpression)
        let noise = ["xcodebuild[", "DVTFilePathFSEvents", "DVTDeveloperPaths", "[MT]"]
        let lines = message.split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in !line.isEmpty && !noise.contains { line.contains($0) } }
        let reason = lines.prefix(2).joined(separator: " ")
        // The step that ended it, from the Builder's own evidence rather than its message.
        if let step = (receipt["steps"] as? [[String: Any]] ?? []).last(where: { !["passed", "noMatches"].contains($0["status"] as? String ?? "") }),
           let command = step["command"] as? String, let result = step["status"] as? String, result != "stopped" {
            let name = (step["check"] as? String ?? step["kind"] as? String ?? "command").capitalized
            let place = "the \(name) step (`\(limitedUTF16(NativeBuilder.scrub(command), to: 160))`)", exit = step["exitCode"] as? Int
            let output = (step["output"] as? String ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .last { line in !line.isEmpty && !noise.contains { line.contains($0) } }
            let last = output.map { " Last output: " + limitedUTF16(HostLane.redact($0), to: 200) } ?? ""
            let diagnostics = (step["output"] as? String ?? "").split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { line in !line.isEmpty && !noise.contains { line.contains($0) } }
                .suffix(6).joined(separator: "\n")
            if step["timedOut"] as? Bool == true {
                return limitedUTF16(BackgroundJobText.timedOutLead + "\((step["timeoutSeconds"] as? Int ?? 900) / 60) minutes in \(place)." + last, to: 600)
            }
            if status == "failed" {
                let ending = result == "unconfirmed" ? "’s result couldn't be confirmed" + (exit.map { " (exit \($0))" } ?? "") : exit.map { " ended with exit \($0)" } ?? " didn't complete"
                let evidence = diagnostics.isEmpty ? "" : "\n" + String(HostLane.redact(diagnostics).suffix(350))
                return limitedUTF16(BackgroundJobText.failedLead + ": \(place)\(ending)." + evidence, to: 600)
            }
        }
        let lead = status == "failed" ? BackgroundJobText.failedLead : "Stopped (\(status))"
        return limitedUTF16(reason.isEmpty ? lead + "; no reason was recorded." : lead + ": " + reason, to: 600)
    }
    /// The app this run left in its own private copy, only if the app itself says it was built from
    /// exactly this commit with nothing modified. Anything else is not handed over as ready.
    static func builtApp(in worktree: URL, revision: String) -> URL? {
        let files = FileManager.default, output = worktree.appendingPathComponent("output")
        for kind in ["staging", "release", "preview"] {
            let folder = output.appendingPathComponent(kind)
            for name in ((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() where name.hasSuffix(".app") && !name.hasPrefix("previous-") {
                let app = folder.appendingPathComponent(name)
                guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
                      let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      info["SilkwireGitRevision"] as? String == revision, info["SilkwireSourceStatus"] as? String == "clean" else { continue }
                return app
            }
        }
        return nil
    }
    func cancel(_ id: UUID) { engines[id]?.stop() }
    func join(_ context: BackgroundWorkContext) async -> HostPhysicalExit {
        // execute() awaits NativeBuilder's complete local finalization. The host
        // verifier still independently establishes all descendant/remote exit.
        guard let request = engines[context.item.id]?.physicalExitRequest,
              request.jobID == context.item.id, request.identity.operationID == context.stepID else {
            return .unconfirmed(reason: "Missing or mismatched job/workspace execution-attempt evidence.")
        }
        let exit = await verifyExit(request)
        engines.removeValue(forKey: context.item.id); receipts.removeValue(forKey: context.item.id)
        return exit
    }
}

/// Dedicated BackgroundAgentSession caller for applications that use model-driven
/// host brokers. Its Handle callback inherits D2 admission and fresh operation fences.
@MainActor final class HostBackgroundAgentJobs {
    private let factory: NativeRoom.Factory
    private let prepare: BackgroundAgentSession.Prepare
    private let handle: BackgroundAgentSession.Handle
    private let verifyExit: HostBackgroundExecution.Join
    private let forbiddenIDs: Set<String>
    private var sessions: [UUID: BackgroundAgentSession] = [:]
    init(factory: @escaping NativeRoom.Factory, forbiddenForegroundProviderIDs: Set<String>,
         prepare: @escaping BackgroundAgentSession.Prepare, handle: @escaping BackgroundAgentSession.Handle,
         verifyExit: @escaping HostBackgroundExecution.Join) {
        self.factory = factory; forbiddenIDs = forbiddenForegroundProviderIDs
        self.prepare = prepare; self.handle = handle; self.verifyExit = verifyExit
    }
    func execute(_ context: BackgroundWorkContext) async throws -> BackgroundWorkStep {
        guard context.mayPerformOperation(), HostExecutionScope.admission != nil else { throw BackgroundWorkError.unavailable }
        let session: BackgroundAgentSession
        if let existing = sessions[context.item.id] { session = existing }
        else {
            session = try BackgroundAgentSession(item: context.item, forbiddenProviderIDs: forbiddenIDs, factory: factory, prepare: prepare, handle: handle)
            sessions[context.item.id] = session
        }
        return try await session.execute(context)
    }
    func cancel(_ id: UUID) { sessions[id]?.invalidate() }
    func join(_ context: BackgroundWorkContext) async -> HostPhysicalExit {
        let exit = await verifyExit(context)
        // Dedicated session identities are never rebound to a foreground room.
        if exit.permitsRelease { sessions.removeValue(forKey: context.item.id) }
        return exit
    }
}
