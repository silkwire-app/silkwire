import Foundation

enum GrokHelperFailure: LocalizedError {
    case validationRequired, missingOrChanged, unsupportedVersion
    var errorDescription: String? {
        switch self {
        case .validationRequired: return GrokHelperConfiguration.validationRequired
        case .missingOrChanged: return "The Grok helper is missing or changed. Nothing launched."
        case .unsupportedVersion: return "This Grok helper version is unsupported. Nothing sent."
        }
    }
}

/// Official launch is a separate validation boundary, not a chat-only policy.
/// The implemented transport can exercise all host routes without exposing an
/// unreviewed executable, configuration discovery or in-process web authority.
struct GrokHelperConfiguration {
    let executable: String
    let root: URL?
    let expectedVersion: String?
    let expectedSHA256: String?
    private let synthetic: Bool
    /// LIVE tests only (nil in the app): a throwaway HOME whose `.grok` holds that test's own
    /// config.toml, or none at all (a fresh account). The helper signs in with the user's own
    /// sign-in file where it is (`testAuthFile`, named by GROK_AUTH_PATH): never copied, and
    /// never read by Silkwire.
    private(set) var testHome: URL? = nil
    private(set) var testAuthFile: URL? = nil
    /// The sign-in file the helper uses: Grok's own in ~/.grok, or a LIVE test's named one.
    var authFile: URL { testAuthFile ?? Self.userGrokHome.appendingPathComponent("auth.json") }
    /// LIVE control runs only: launch WITHOUT Silkwire's agent profile and skip the tool check,
    /// to show what the profile prevents. Always false in the app.
    private(set) var testWithoutProfile = false
    static var official: Self { Self(executable: ProviderPaths.grok, root: nil, expectedVersion: nil, expectedSHA256: nil, synthetic: false) }

    /// grok-builtin-tools-off-1 (Dec 13): every helper launch names this Grok Build agent profile
    /// (`grok … agent --no-leader --agent-profile <file> stdio`). It takes the place of whatever
    /// agent or permission mode the user's ~/.grok/config.toml picks for its tools, and offers
    /// the model no built-in tool at all: a curated toolset (injectDefaultTools: false) that
    /// allows only todo_write, which disallowedTools then removes, together with the two MCP
    /// meta-tools (search_tool, use_tool) that Grok otherwise always keeps. A tool Grok adds
    /// later isn't on the allowlist, so it isn't offered either. Silkwire's own tools are not
    /// Grok tools (they are requests written in the reply, NativeRoom), so they stay.
    /// Grok 1.0.104 (Dec 13): `_x.ai/session/info` reports 0 tool definitions for a session
    /// opened or resumed under this profile, 24 without it. Two traps, both covered by
    /// GrokBuildRPC's check after every session/new and session/resume:
    /// - The profile is not stored with the session: resumed without it, the toolset is back.
    /// - An allowlist entry Grok doesn't know makes it keep its FULL toolset ("tools allowlist
    ///   had unmappable entries; keeping full grok toolset"), and an empty allowlist does too.
    /// `--no-leader`: Grok's shared leader process sets agent config at its own startup, so a
    /// launch that joined one could ignore this profile.
    static let agentProfileName = "silkwire-no-builtin-tools"
    static let agentProfileFile = "silkwire-agent-profile.md"
    static let agentProfile = """
    ---
    name: \(agentProfileName)
    description: A Silkwire room seat. Grok Build's built-in tools are off. Silkwire's own tools are requests written in the reply.
    injectDefaultTools: false
    tools: [todo_write]
    disallowedTools: [todo_write, search_tool, use_tool]
    ---

    """
    /// The agent a session must report before Silkwire sends it anything; nil only in a LIVE
    /// control run (testWithoutProfile).
    var requiredAgentProfile: String? { testWithoutProfile ? nil : Self.agentProfileName }
    static let validationRequired = "Grok isn’t installed or isn’t signed in. Install Grok Build, then sign in with `grok login`."
    var installed: Bool { ProviderPaths.isExecutable(executable) }
    var isSynthetic: Bool { synthetic }

    #if SILKWIRE_TEST_HARNESS
    static func fixture(executable: String, root: URL, version: String = "grok-fixture-1") throws -> Self {
        let canonical = try NativeTemporaryDirectory.canonical(root)
        guard canonical.path.hasPrefix("/private/tmp/") || canonical.path.hasPrefix("/private/var/folders/") else { throw nativeFailure("Grok fixtures require an OS temporary root.") }
        return Self(executable: executable, root: canonical, expectedVersion: version,
                    expectedSHA256: NativeScopedRoot.sha256(try Data(contentsOf: URL(fileURLWithPath: executable))), synthetic: true)
    }
    /// LIVE tests only: the official helper, sandbox and arguments, but with HOME and GROK_HOME
    /// in `home` (a throwaway folder in an OS temporary folder, never ~/.grok), signed in with
    /// `authFile` (the user's own Grok sign-in file, used where it is).
    static func official(testHome home: URL, authFile: URL, withoutProfile: Bool = false) throws -> Self {
        let canonical = try NativeTemporaryDirectory.canonical(home)
        guard canonical.path.hasPrefix("/private/tmp/") || canonical.path.hasPrefix("/private/var/folders/") else { throw nativeFailure("A Grok test home must be in an OS temporary folder.") }
        guard authFile.lastPathComponent == "auth.json", authFile.deletingLastPathComponent().lastPathComponent == ".grok" else { throw nativeFailure("A Grok test signs in only with a .grok/auth.json file.") }
        var made = official
        made.testHome = canonical; made.testAuthFile = authFile.standardizedFileURL; made.testWithoutProfile = withoutProfile
        return made
    }
    #endif

    /// The user's own Grok sign-in home. The official helper keeps its subscription
    /// sign-in here, the same way Codex keeps its own in ~/.codex.
    static var userGrokHome: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".grok") }

    /// `reusing`: a live room keeps one private run folder for its whole helper lifetime,
    /// so a quiet reconnect resumes the session in the same folder it was opened in.
    func validate(reusing existing: URL? = nil) async throws -> URL {
        guard synthetic else { return try await validateOfficial(reusing: existing) }
        guard let root, let expectedVersion, let expectedSHA256 else { throw GrokHelperFailure.validationRequired }
        guard executable.hasPrefix("/"), installed,
              try NativeScopedRoot.sha256(Data(contentsOf: URL(fileURLWithPath: executable))) == expectedSHA256 else { throw GrokHelperFailure.missingOrChanged }
        try prepare(root)
        let result = try await NativeProcess.run(executable: "/usr/bin/sandbox-exec", arguments: ["-p", profile(root), executable, "--no-auto-update", "version"], directory: root, environment: environment(root), timeoutSeconds: 3, outputLimit: 16_384, boundedIO: true)
        guard !result.truncated, result.exitCode == 0, result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == expectedVersion else { throw GrokHelperFailure.unsupportedVersion }
        return root
    }
    /// Official helper: same standard as Codex. It uses Jason's own Grok sign-in
    /// and normal network; Silkwire gives each room's live helper one private run folder.
    private func validateOfficial(reusing existing: URL?) async throws -> URL {
        guard executable.hasPrefix("/"), installed else { throw GrokHelperFailure.validationRequired }
        guard FileManager.default.fileExists(atPath: authFile.path) else { throw GrokHelperFailure.validationRequired }
        let reused = existing.flatMap { isRunFolder($0) && FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let fresh = reused ?? SilkwireTemporary.directory.appendingPathComponent("silkwire-grok-\(UUID().uuidString)", isDirectory: true)
        if reused == nil { try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        do {
            let root = try NativeTemporaryDirectory.canonical(fresh)
            try prepare(root)
            let result = try await NativeProcess.run(executable: "/usr/bin/sandbox-exec", arguments: ["-p", profile(root), executable, "--no-auto-update", "version"], directory: root, environment: environment(root), timeoutSeconds: 10, outputLimit: 16_384, boundedIO: true)
            guard !result.truncated, result.exitCode == 0, result.stdout.hasPrefix("grok ") else { throw GrokHelperFailure.unsupportedVersion }
            return root
        } catch {
            // Never leave a half-made run folder behind when the check fails.
            if reused == nil { try? FileManager.default.removeItem(at: fresh) }
            throw error
        }
    }
    /// Only a folder this configuration made (`silkwire-grok-<UUID>` in the OS temporary
    /// folder) is ever reused or removed. A synthetic fixture root is never removed.
    private func isRunFolder(_ url: URL) -> Bool {
        guard !synthetic, let parent = try? NativeTemporaryDirectory.canonical(SilkwireTemporary.directory),
              let folder = try? NativeTemporaryDirectory.canonical(url) else { return false }
        let name = folder.lastPathComponent
        return folder.deletingLastPathComponent().path == parent.path && name.hasPrefix("silkwire-grok-") && UUID(uuidString: String(name.dropFirst("silkwire-grok-".count))) != nil
    }
    /// The room closed its live helper for good: remove its private run folder.
    func discardRunFolder(_ url: URL) { if isRunFolder(url) { try? FileManager.default.removeItem(at: url) } }
    private func prepare(_ root: URL) throws {
        for component in ["home", "home/.grok", "tmp", "workspace"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(component), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // Written fresh before every launch (a reused run folder too), owner-only.
        let file = root.appendingPathComponent(Self.agentProfileFile)
        try Data(Self.agentProfile.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    func environment(_ root: URL) -> [String: String] {
        let home = synthetic ? root.appendingPathComponent("home").path : testHome?.path ?? NSHomeDirectory()
        let grokHome = synthetic ? root.appendingPathComponent("home/.grok").path : testHome?.appendingPathComponent(".grok").path ?? Self.userGrokHome.path
        var result = ["PATH": synthetic ? "/usr/bin:/bin:/usr/sbin:/sbin" : "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home,
                      "CFFIXED_USER_HOME": home,
                      "GROK_HOME": grokHome, "TMPDIR": root.appendingPathComponent("tmp").path + "/",
                      "GROK_DISABLE_AUTOUPDATER": "1", "GROK_MEMORY": "0", "GROK_SUBAGENTS": "0", "GROK_GOAL": "0", "GROK_WORKFLOWS": "0", "GROK_WEB_FETCH": "0"]
        for vendor in ["CLAUDE", "CURSOR"] { for feature in ["SKILLS", "RULES", "AGENTS", "MCPS", "HOOKS"] { result["GROK_\(vendor)_\(feature)_ENABLED"] = "0" } }
        // A LIVE test home signs in with the user's own sign-in file, named in place.
        if !synthetic, testHome != nil { result["GROK_AUTH_PATH"] = authFile.path }
        return result
    }
    func profile(_ root: URL) -> String {
        func q(_ text: String) -> String { (try? nativeJSON(text)) ?? "\"\"" }
        if !synthetic {
            // Same shape as Silkwire's Codex runtime sandbox: network allowed, no
            // AppleEvents, home reads limited to the run folder and ~/.grok, writes
            // limited to the run folder and ~/.grok.
            let home = q(NSHomeDirectory()), run = q(root.path), grok = q(Self.userGrokHome.path)
            // A LIVE test home (in an OS temporary folder) may be written like ~/.grok, and so may
            // the sign-in file it names and that file's own lock and refresh files, nothing else.
            func pattern(_ text: String) -> String { text.map { $0.isLetter || $0.isNumber || $0 == "/" ? String($0) : "\\" + String($0) }.joined() }
            let testWrites = testHome.map { " (subpath \(q($0.path))) (regex #\"^" + pattern(authFile.path) + "\")" } ?? ""
            return """
            (version 1)
            (allow default)
            (deny appleevent-send)
            (deny file-read-data (require-all (subpath \(home)) (require-not (require-any (subpath \(run)) (subpath \(grok))))))
            (deny file-write* (require-not (require-any (subpath \(run)) (subpath \(grok))\(testWrites) (subpath "/private/var/folders") (literal "/dev/null") (literal "/dev/tty"))))
            """
        }
        let reads = [root.path, "/System", "/usr", "/bin", "/sbin", "/opt/homebrew", "/Applications/Xcode.app", "/Library/Developer", "/Library/Apple", "/private/var/db/dyld", "/dev/fd"].map { "(subpath \(q($0)))" }.joined(separator: " ")
        return """
        (version 1)
        (allow default)
        (deny network*)
        (deny appleevent-send)
        (deny mach-lookup)
        (deny process-fork)
        (deny process-info* (target others))
        (deny sysctl-read (sysctl-name "kern.procargs2"))
        (deny file-read-data (require-not (require-any (literal "/") (literal "/dev/null") (literal "/dev/random") (literal "/dev/urandom") \(reads))))
        (deny file-write* (require-not (require-any (subpath \(q(root.path))) (literal "/dev/null"))))
        """
    }
    /// grok-builtin-tools-off-1: `--agent-profile` (see agentProfile) turns every built-in tool
    /// off, whatever ~/.grok/config.toml says; `--no-leader` keeps it this process's own agent.
    func arguments(root: URL) -> [String] {
        let agent = testWithoutProfile ? ["agent", "--no-leader"]
            : ["agent", "--no-leader", "--agent-profile", root.appendingPathComponent(Self.agentProfileFile).path]
        return ["-p", profile(root), executable, "--no-auto-update", "--no-memory", "--no-subagents", "--disable-web-search"] + agent + ["stdio"]
    }
}

/// Ordered protocol work stays off-main, with a bounded queue and bounded ingress.
/// A single-prompt owner (the old fresh-per-turn design) bounds the whole process; a live
/// owner bounds each turn, and the process itself stays under its lifetime output budget.
private final class GrokRPCWorker: @unchecked Sendable {
    enum Command { case start, session(String), resume(String, String, [String]), configure(String, String), billing, prompt(String, [GrokBuildRPC.Image]), cancel, eof }
    private let queue = DispatchQueue(label: "app.silkwire.grok-acp", qos: .userInitiated)
    private var rpc: GrokBuildRPC
    private var incoming = 0, messages = 0
    private var lifetimeBytes = 0
    private var failed = false
    init(live: Bool, requiredAgent: String?) { rpc = GrokBuildRPC(replyLimit: GrokLimits.replyBytes, singlePrompt: !live, inputLimit: 4 * 1024 * 1024, requiredAgent: requiredAgent) }
    func receive(_ data: Data, deliver: @escaping @MainActor (Int, Result<[GrokBuildRPC.Event], Error>) -> Void) {
        // Synchronous on the stdout reader. Kernel pipe backpressure bounds unread
        // data while the serial worker decodes; the UI only receives decoded events.
        queue.sync { [self] in
            guard !failed else { return }
            lifetimeBytes += data.count
            let total = lifetimeBytes
            do {
                incoming += data.count; messages += data.filter { $0 == 10 }.count
                guard incoming <= 8 * 1024 * 1024, messages <= 2048 else { throw GrokBuildRPC.Failure.outputLimit }
                let events = try rpc.receive(data)
                guard !events.isEmpty else { return }
                DispatchQueue.main.async { deliver(total, .success(events)) }
            } catch { failed = true; DispatchQueue.main.async { deliver(total, .failure(error)) } }
        }
    }
    func command(_ command: Command, deliver: @escaping (Result<[GrokBuildRPC.Event], Error>) -> Void) {
        queue.async { [self] in
            do {
                let packet: Data?
                switch command {
                case .start: packet = try rpc.start()
                case .session(let cwd): packet = try rpc.createSession(cwd: cwd)
                case .resume(let id, let cwd, let finished):
                    rpc.restoreFinishedIDs(finished)
                    packet = try rpc.resumeSession(id, cwd: cwd)
                case .configure(let configID, let value):
                    packet = try rpc.setOption(configID: configID, value: value)
                case .billing: packet = try rpc.billing()
                case .prompt(let text, let images):
                    // Each turn of a live session gets the same ingress bound one fresh process had.
                    incoming = 0; messages = 0
                    packet = try rpc.prompt(text, images: images)
                case .cancel: packet = try rpc.cancel()
                case .eof: try rpc.finishCompletedStream(); packet = nil
                }
                let events: [GrokBuildRPC.Event] = packet.map {
                    if case .prompt = command { return [.sendPrompt($0)] }; return [.send($0)]
                } ?? []
                DispatchQueue.main.async { deliver(.success(events)) }
            } catch { failed = true; DispatchQueue.main.async { deliver(.failure(error)) } }
        }
    }
    func drained(_ deliver: @escaping () -> Void) { queue.async { DispatchQueue.main.async(execute: deliver) } }
}

@MainActor final class GrokBuildChannel {
    private let worker: GrokRPCWorker
    private var process: NativeProcess?
    private var waiter: CheckedContinuation<Void, Error>?
    private var timer: Task<Void, Never>?
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []
    private var phase = ""
    private var failed: Error?
    private var exited = false, draining = false, stopped = false
    private var outputBytes = 0
    private var completion: String?
    private(set) var promptRejection: NSError?
    private var configureRejected = false
    /// sidebar-usage-1: the last `x.ai/billing` answer (nil: refused or not asked).
    private var planReading: GrokPlanReading?
    private(set) var billingRefusedCode: Int?
    private(set) var appliedOptions: [String: String] = [:]
    private var submitted: (() -> Void)?
    private(set) var finishedID: String?
    private var idleDeadline = ContinuousClock.now
    private var turnDeadline: ContinuousClock.Instant?
    private(set) var exitCode: Int32?
    private var session: String?
    private(set) var supportsImages = false
    private var resumeRefused = false
    private let root: URL
    let replyDeadline: Double
    /// Live: one process and one ACP session serve many turns (like Codex's app-server
    /// channel, NativeCodexTransport.swift `NativeCodexRPC`). Not live: one prompt, then
    /// EOF, physical exit and an ordered decode join before the reply is accepted.
    let live: Bool
    var onText: ((String) -> Void)?
    /// grok-latency-2: a progress event (thought chunk or compaction notice) during a reply.
    var onProgress: (() -> Void)?
    var onPID: ((Int32) -> Void)?
    /// Live: this process failed while no request was waiting (between turns). The error is
    /// the raw failure; `connectionClosed` means it simply exited.
    var onIdleFailure: ((Error) -> Void)?
    /// grok-stay-connected: a built-in tool Grok reached for, and what became of it
    /// (`GrokBuildRPC.ToolOutcome`: announced, refused, cancelled-turn, failed). A tool reported
    /// as going ahead is a failure instead (`ranTool`, `ranStatus`).
    var onTool: ((String, String) -> Void)?
    /// The tool the helper reported going ahead without Silkwire's approval, and the status it
    /// reported ("in_progress", "completed" or "unrecognized"); that ended this process's reply.
    private(set) var ranTool: String?
    private(set) var ranStatus: String?
    /// grok-stay-connected-2: this prompt's permission request that offered no Reject choice,
    /// answered Cancelled (which cancels Grok's turn). Reset with each prompt.
    private(set) var cancelledTurnTool: String?
    private(set) var text = ""
    private(set) var supportsResume = false
    /// The last live reply's chunks and response carried one matching `_meta.promptId`.
    private(set) var lastPromptFenced = false
    /// Compaction notices this process has reported (GrokBuildRPC.Event.compacted).
    private(set) var compactions = 0
    /// Lifetime bytes this process has written. NativeProcessOutputBudget bounds a whole
    /// process, so a live owner retires it well before the bound and resumes the session.
    private(set) var stdoutBytes = 0, stderrBytes = 0
    init(configuration: GrokHelperConfiguration, root: URL, replyDeadline: Double = GrokLimits.idleSeconds, live: Bool = false) throws {
        self.root = root; self.replyDeadline = replyDeadline; self.live = live
        let worker = GrokRPCWorker(live: live, requiredAgent: configuration.requiredAgentProfile)
        self.worker = worker
        process = try NativeProcess(executable: "/usr/bin/sandbox-exec", arguments: configuration.arguments(root: root), directory: root.appendingPathComponent("workspace"), environment: configuration.environment(root),
            outputBudget: NativeProcessOutputBudget(stdout: 8 * 1024 * 1024, stderr: 65_536, pending: 524_288), onOutputLimit: { [weak self] in self?.fail(GrokBuildRPC.Failure.outputLimit) },
            stdoutOnReader: { [weak self] data in
                worker.receive(data) { [weak self] total, result in
                    self?.stdoutBytes = total
                    self?.events(result)
                }
            }, stderr: { [weak self] data in self?.stderrBytes += data.count /* Never expose or persist raw helper diagnostics. */ }, onExit: { [weak self] code in self?.physicalExit(code) })
    }
    var pid: Int32? { process?.pid }
    var sessionID: String? { session }
    /// Idle, healthy and still running: a live owner may send its next prompt here.
    var usable: Bool { live && !stopped && !exited && failed == nil && waiter == nil && process?.isRunning == true }
    /// Retire after this turn: half the lifetime budget is used.
    var nearBudget: Bool { stdoutBytes > 4 * 1024 * 1024 || stderrBytes > 32_768 || outputBytes > 2 * 1024 * 1024 }
    func authenticate() async throws { try await request(.start, phase: "connect", timeout: 10) }
    func createSession() async throws { try await request(.session(root.appendingPathComponent("workspace").path), phase: "session", timeout: 10) }
    /// True when the helper continued the session; false when it refused (session gone).
    func resume(_ id: String, finishedIDs: [String] = []) async throws -> Bool {
        resumeRefused = false
        try await request(.resume(id, root.appendingPathComponent("workspace").path, finishedIDs), phase: "session", timeout: 10)
        return !resumeRefused
    }
    /// One option on the session that already exists. A rejection leaves the helper up.
    func setOption(configID: String, value: String) async throws -> [String: String] {
        configureRejected = false
        appliedOptions = [:]
        try await request(.configure(configID, value), phase: "configure", timeout: 15)
        if configureRejected { throw nativeInputRefusal("Grok did not apply \(configID). Nothing was sent; Grok is still connected.") }
        return appliedOptions
    }
    /// sidebar-usage-1: the plan's usage from Grok Build's own `x.ai/billing` request. Needs only
    /// `authenticate()`: no session, no prompt. Nil when the helper refused the request.
    func billing() async throws -> GrokPlanReading? {
        planReading = nil; billingRefusedCode = nil
        try await request(.billing, phase: "billing", timeout: 20)
        return planReading
    }
    func reply(_ prompt: String, images: [GrokBuildRPC.Image] = [], deadline: ContinuousClock.Instant, onSubmitted: (() -> Void)? = nil) async throws -> String {
        submitted = onSubmitted; finishedID = nil
        defer { submitted = nil }
        guard images.isEmpty || supportsImages else { throw GrokBuildRPC.Failure.unsupportedInput }
        if live { text = ""; completion = nil; promptRejection = nil; lastPromptFenced = false; cancelledTurnTool = nil }
        try await request(.prompt(prompt, images), phase: "reply", timeout: replyDeadline, turnDeadline: deadline)
        if let failed { throw Self.sanitized(failed) }
        if let promptRejection { throw promptRejection }
        let failure: GrokBuildRPC.Failure
        switch completion {
        case "refusal", "refused": failure = .providerRefused
        case "end_turn" where text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: failure = .emptyReply
        case "end_turn": return text
        default: failure = .unsupportedStop
        }
        let error = Self.sanitized(failure) as NSError
        if live { promptRejection = error }
        throw error
    }
    private func request(_ command: GrokRPCWorker.Command, phase: String, timeout: Double, turnDeadline: ContinuousClock.Instant? = nil) async throws {
        guard !stopped, !exited, waiter == nil, failed == nil else { throw Self.sanitized(failed ?? GrokBuildRPC.Failure.connectionClosed) }
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                self.phase = phase; waiter = continuation
                idleDeadline = .now + .seconds(timeout)
                self.turnDeadline = turnDeadline
                timer = Task { [weak self] in
                    while let self, !Task.isCancelled {
                        let next = self.nextExpiry
                        do { try await Task.sleep(until: next.at, clock: .continuous) } catch { return }
                        if self.expireIfDue() { return }
                    }
                }
                worker.command(command) { [weak self] in self?.events($0) }
            }
        }, onCancel: { Task { @MainActor [weak self] in self?.cancel() } })
    }
    private var nextExpiry: (at: ContinuousClock.Instant, reason: GrokBuildRPC.Failure) {
        if let turnDeadline, turnDeadline <= idleDeadline { return (turnDeadline, .hardTimeout) }
        return (idleDeadline, .timedOut)
    }
    /// Apply the same monotonic cutoff to the timer and to queued helper events.
    /// A late completion or progress frame cannot win a race with the timer task.
    private func expireIfDue() -> Bool {
        let expiry = nextExpiry
        guard waiter != nil, ContinuousClock.now >= expiry.at else { return false }
        fail(expiry.reason)
        return true
    }
    private func events(_ result: Result<[GrokBuildRPC.Event], Error>) {
        guard !stopped, failed == nil, !expireIfDue() else { return }
        do {
            for event in try result.get() {
                if expireIfDue() { return }
                switch event {
                case .send(let data), .sendPrompt(let data):
                    if data.count > 4 * 1024 * 1024 - outputBytes {
                        // A valid frame exceeded only this process's remaining budget.
                        // No part has been queued. The owner can resume and submit it once.
                        if case .sendPrompt = event { throw GrokBuildRPC.Failure.freshHelperRequired }
                        throw GrokBuildRPC.Failure.outputLimit
                    }
                    outputBytes += data.count
                    guard let process else { throw GrokBuildRPC.Failure.connectionClosed }
                    do { try process.write(data) } catch { throw GrokBuildRPC.Failure.connectionClosed }
                    if case .sendPrompt = event {
                        submitted?(); submitted = nil
                    }
                case .connected: if phase == "connect" { resolve() }
                case .imageSupport(let value): supportsImages = value
                case .resumeSupport(let value): supportsResume = value
                case .sessionReady(let id): session = id; if phase == "session" { resolve() }
                case .resumeRefused: resumeRefused = true; session = nil; if phase == "session" { resolve() }
                case .configured(let values):
                    appliedOptions = values
                    if phase == "configure" { resolve() }
                case .configureRejected:
                    configureRejected = true
                    if phase == "configure" { resolve() }
                case .billing(let reading):
                    planReading = reading
                    if phase == "billing" { resolve() }
                case .billingRefused(let code):
                    billingRefusedCode = code
                    if phase == "billing" { resolve() }
                case .progress: if phase == "reply" { idleDeadline = .now + .seconds(replyDeadline); onProgress?() }
                case .text(let value): idleDeadline = .now + .seconds(replyDeadline); text += value; onText?(value)
                case .finishedID(let id): finishedID = id
                case .fenced(let value): lastPromptFenced = value
                case .providerFailure(let failure):
                    phase = ""; timer?.cancel(); timer = nil
                    let pending = waiter; waiter = nil
                    pending?.resume(throwing: failure)
                case .promptRejected(let failure, let code, let httpStatus):
                    guard live, phase == "reply" else { throw GrokBuildRPC.Failure.invalidState }
                    promptRejection = Self.sanitized(failure, providerCode: code, httpStatus: httpStatus) as NSError
                    phase = ""; resolve()
                case .compacted: compactions += 1
                case .toolActivity(let name, let outcome):
                    // Silkwire never approves a built-in tool: one reported going ahead is stopped
                    // with this process. Anything else is the turn going on (announced, refused,
                    // failed) or, for cancelled-turn, Grok's own end of the turn arriving next.
                    if outcome.hasPrefix(GrokBuildRPC.ToolOutcome.ranPrefix) {
                        ranTool = name; ranStatus = String(outcome.dropFirst(GrokBuildRPC.ToolOutcome.ranPrefix.count))
                        throw GrokBuildRPC.Failure.runtimeToolRequested
                    }
                    if outcome == GrokBuildRPC.ToolOutcome.cancelledTurn, phase == "reply" { cancelledTurnTool = name }
                    if phase == "reply" { idleDeadline = .now + .seconds(replyDeadline) }
                    onTool?(name, outcome)
                case .completed(let reason):
                    guard phase == "reply", completion == nil else { throw GrokBuildRPC.Failure.ambiguousCompletion }
                    completion = reason
                    if live {
                        // Every chunk before this response was decoded first (one ordered
                        // worker). The process stays up for the room's next turn.
                        phase = ""; resolve(); continue
                    }
                    draining = true
                    // EOF ends this process generation. No next prompt is allowed.
                    // Completion is not accepted until physical exit + ordered decode join.
                    process?.closeInput()
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(3))
                        guard let self, !self.exited, self.failed == nil else { return }
                        self.fail(nativeFailure("Grok did not close its completed stream. Reply remains unconfirmed; reconnect before continuing."))
                    }
                }
            }
        } catch { fail(error) }
    }
    private func resolve() { timer?.cancel(); timer = nil; let pending = waiter; waiter = nil; pending?.resume() }
    private func fail(_ error: Error) {
        guard failed == nil else { return }; failed = error
        timer?.cancel(); timer = nil; process?.terminate()
        let pending = waiter; waiter = nil; pending?.resume(throwing: Self.sanitized(error))
        if pending == nil, live { onIdleFailure?(error) }
    }
    static func sanitized(_ error: Error, providerCode: Int? = nil, httpStatus: Int? = nil) -> Error {
        if (error as NSError).domain == "Silkwire.Grok" { return error }
        let failure = error as? GrokBuildRPC.Failure
        let detail: String
        switch failure {
        case .signInRequired: detail = "Grok sign-in was not confirmed. Check Connections."
        case .unsupportedVersion: detail = "Grok returned an unsupported ACP version."
        case .timedOut: detail = "Grok timed out waiting for progress."
        case .hardTimeout: detail = "Grok maximum turn duration reached."
        case .ambiguousCompletion: detail = "Grok returned a late or mismatched reply."
        case .runtimeToolRequested: detail = "Grok's helper reported a built-in tool going ahead without Silkwire's approval, so Silkwire stopped the helper."
        case .outputLimit: detail = "Grok exceeded the protocol or output limit."
        case .replyTooLong: detail = "Grok's reply passed 1 MiB, the most Silkwire takes in one reply, so Silkwire ended it."
        case .builtInToolsNotOff: detail = "Silkwire couldn't confirm that Grok Build's built-in tools are off, so it sent Grok nothing. Update Grok Build (1.0.104 or later), then reconnect Grok."
        case .unsupportedInput: detail = "Grok did not advertise image input."
        case .freshHelperRequired: detail = "The Grok helper reached its lifetime write limit before sending."
        case .invalidMessage: detail = "Grok returned a malformed reply."
        case .invalidState: detail = "Grok was in an unexpected protocol state."
        case .connectionClosed: detail = "The Grok helper connection closed."
        case .helperExited: detail = "The Grok helper exited unexpectedly."
        case .providerRejected:
            var reason = providerCode.map { "request error \($0)" } ?? "a request error"
            if let httpStatus, (400...599).contains(httpStatus), httpStatus != providerCode {
                reason += " (HTTP \(httpStatus), \(HTTPURLResponse.localizedString(forStatusCode: httpStatus)))"
            }
            detail = "The Grok provider returned " + reason + "."
        case .providerCancelled: detail = "Turn cancelled"
        case .providerRefused: detail = "The Grok provider refused the request."
        case .sessionExpired: detail = "The Grok session is unavailable or expired."
        case .rateLimited: detail = "The Grok provider rate limit was reached."
        case .emptyReply: detail = "Grok completed without reply text."
        case .unsupportedStop: detail = "Grok stopped without completing its reply."
        case nil: detail = "Grok failed for an unknown reason."
        }
        return NSError(domain: "Silkwire.Grok", code: 1, userInfo: [NSLocalizedDescriptionKey: detail, "grokFailure": failure?.rawValue ?? "unknown"])
    }
    static func lostConnection(_ error: Error) -> Bool {
        let reason = (sanitized(error) as NSError).userInfo["grokFailure"] as? String
        return reason == "connectionClosed" || reason == "helperExited"
    }
    private func physicalExit(_ code: Int32) {
        worker.command(.eof) { [weak self] result in
            guard let self else { return }
            self.exited = true; self.exitCode = code; self.process = nil
            if !self.stopped, self.failed == nil, !self.expireIfDue() {
                do {
                    if code != 0 { throw GrokBuildRPC.Failure.helperExited }
                    _ = try result.get()
                    guard self.draining, code == 0, self.completion != nil else { throw GrokBuildRPC.Failure.connectionClosed }
                    self.resolve()
                } catch { self.fail(error) }
            }
            let waiters = self.shutdownWaiters; self.shutdownWaiters = []; waiters.forEach { $0.resume() }
        }
    }
    func cancel() {
        guard !stopped else { return }
        stopped = true; timer?.cancel(); timer = nil
        let pending = waiter; waiter = nil; pending?.resume(throwing: CancellationError())
        guard let process, phase == "reply", failed == nil else { process?.terminate(); return }
        // Give the ordered writer a chance to deliver ACP cancel before killing a
        // hung helper. stopped fences every ordinary frame immediately.
        worker.command(.cancel) { result in
            if case .success(let events) = result { for case .send(let packet) in events { try? process.write(packet) } }
            process.closeInput()
        }
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            if !exited { process.terminate() }
        }
    }
    func shutdown() async {
        if !exited { cancel() }
        guard !exited else { return }
        await withCheckedContinuation { shutdownWaiters.append($0) }
    }
}

// MARK: - grok-parity-1: is there a Grok sign-in Silkwire can use?
extension GrokHelperConfiguration {
    /// False only when Grok's sign-in file clearly holds no sign-in (savedLoginFile == .none): none
    /// there, or "{}" (2 bytes, what a cancelled `grok login` leaves, grok 1.0.104). A file Silkwire
    /// can't read is not called a sign-out: the usage read goes on and says what Grok's helper says.
    /// A fixture has none and answers through its scripted helper instead. (Usage reads only;
    /// sign-in uses signInCheck.)
    var hasSavedSignIn: Bool {
        if isSynthetic { return true }
        return savedLoginFile() != .none
    }
    /// The file Grok keeps its saved sign-in in: ~/.grok/auth.json, or the fixture's own
    /// home/.grok/auth.json (its helper's GROK_HOME).
    var loginFile: URL {
        if synthetic, let root { return root.appendingPathComponent("home/.grok/auth.json") }
        return Self.userGrokHome.appendingPathComponent("auth.json")
    }
    /// What the saved-login file says, without reading a byte of it: the file is opened for
    /// reading (proving it can be read) and its size taken from the open file, then it's closed.
    /// - none: there is no such file (and the folders above it could be searched), or it holds at
    ///   most 2 bytes ("{}", what a cancelled `grok login` leaves), which can't be a sign-in.
    /// - present: a readable file with more in it.
    /// - unreadable: anything else (permission denied, not a plain file, any other error).
    func savedLoginFile() -> GrokSavedLoginFile {
        let fd = open(loginFile.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .none : .unreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return .unreadable }
        return info.st_size > 2 ? .present : .none
    }
    /// What Grok's saved sign-in is. First the file (savedLoginFile), then, only for a saved login,
    /// Grok's own helper: a helper of its own (own run folder) connects and runs its cached_token
    /// step, exactly as a room's would. No session, no prompt, nothing sent to a model; it exits.
    /// - noSavedLogin: the file clearly says nobody is signed in. The only answer after which
    ///   Silkwire may start `grok login` by itself.
    /// - confirmed: Grok accepted the saved sign-in.
    /// - savedNotAccepted: there is a saved sign-in and Grok's sign-in step refused it (expired).
    ///   Signing in again is then the person's own choice, after a warning.
    /// - couldNotCheck: the file couldn't be read, or the helper didn't start, timed out or failed
    ///   any other way. Never a reason to start a sign-in.
    /// Why it matters: grok 1.0.104 empties ~/.grok/auth.json the moment `grok login` starts, so a
    /// login started on a wrong answer signs the person out of Grok in every app on this Mac.
    @MainActor func signInCheck() async -> GrokSignInCheck {
        guard installed else { return .couldNotCheck }
        switch savedLoginFile() {
        case .none: return .noSavedLogin
        case .unreadable: return .couldNotCheck
        case .present: break
        }
        guard let root = try? await validate() else { return .couldNotCheck }
        guard let channel = try? GrokBuildChannel(configuration: self, root: root, live: true) else { discardRunFolder(root); return .couldNotCheck }
        var result = GrokSignInCheck.confirmed
        do { try await channel.authenticate() } catch {
            result = (error as NSError).userInfo["grokFailure"] as? String == GrokBuildRPC.Failure.signInRequired.rawValue
                || error as? GrokBuildRPC.Failure == .signInRequired ? .savedNotAccepted : .couldNotCheck
        }
        await channel.shutdown()
        discardRunFolder(root)
        return result
    }
}
enum GrokSavedLoginFile: Equatable { case none, present, unreadable }
enum GrokSignInCheck: Equatable { case noSavedLogin, confirmed, savedNotAccepted, couldNotCheck }
