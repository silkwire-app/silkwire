import Foundation
import AppKit
import Combine

/// Sign-in is owned by the official provider tools. No auth URL, code, token,
/// private subprocess output or password is persisted, logged or sent to a room.
@MainActor final class NativeProviderSetup: ObservableObject {
    @Published private(set) var agent: String?
    @Published private(set) var message = ""
    /// grok-parity-1 fix: Grok found a saved sign-in it won't accept (expired) and is waiting for the
    /// person to choose Continue (sign in again, which signs Grok out everywhere on this Mac) or
    /// Cancel (keep it). `message` is the warning meanwhile. Nothing has changed yet.
    @Published private(set) var grokChoice = false
    private var operation: Task<Void, Never>?
    private var channel: NativeCodexRPC?
    private var generation = UUID()
    private var loginID: String?
    private var loginEvents: [String: Bool] = [:]
    private let codex: String, claude: String
    /// grok-parity-1: nil resolves Grok at each sign-in, so a grok installed after this object was
    /// made (Install for me) is found. Tests pass a fixture.
    private let grokOverride: String?
    /// Whose saved sign-in the check reads (GrokHelperConfiguration.signInCheck, the real check
    /// path, file first). nil is the official Grok at each sign-in; tests pass the fixture.
    private let grokCheck: GrokHelperConfiguration?
    /// Where a Grok sign-in is: what Cancel says depends on it.
    private enum GrokPhase { case checking, choosing, loginStarted }
    private var grokPhase: GrokPhase?
    private var grokChoiceWaiter: CheckedContinuation<Bool, Never>?
    private let directory: URL?
    private let openBrowser: (URL) -> Bool
    private let loginTimeout: Double
    init(codex: String = ProviderPaths.codex, claude: String = ProviderPaths.claude, grok: String? = nil,
         grokCheck: GrokHelperConfiguration? = nil,
         directory: URL? = nil, loginTimeout: Double = 600, openBrowser: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.codex = codex; self.claude = claude; self.grokOverride = grok
        self.grokCheck = grokCheck
        self.directory = directory
        self.loginTimeout = loginTimeout; self.openBrowser = openBrowser
    }
    /// grok-parity-1: the address `grok login` prints when it couldn't open the browser itself.
    /// Only https://auth.x.ai, with no user, password, port or fragment.
    static func validatedGrokURL(_ value: String) -> URL? {
        guard value.utf8.count <= 16_384, let url = URL(string: value),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.lowercased() == "auth.x.ai",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              parts.fragment == nil else { return nil }
        return url
    }
    /// The first auth.x.ai address after "Open this URL to sign in:" in `grok login`'s output.
    static func grokFallbackURL(in output: String) -> URL? {
        guard let marker = output.range(of: "Open this URL to sign in:") else { return nil }
        for word in output[marker.upperBound...].split(whereSeparator: { $0.isWhitespace }) where word.hasPrefix("https://") {
            return validatedGrokURL(String(word))
        }
        return nil
    }
    static func validatedOpenAIURL(_ value: String) -> URL? {
        guard value.utf8.count <= 16_384, let url = URL(string: value),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
              ["auth.openai.com", "chatgpt.com"].contains(host),
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              parts.fragment == nil else { return nil }
        return url
    }
    func signIn(_ provider: String, completed: @escaping () -> Void) {
        guard !WorkspaceEnvironment.current.agentTest && !WorkspaceEnvironment.current.remoteTest else { message = "Private agent tests cannot inspect or change provider sign-ins."; return }
        guard agent == nil, ["codex", "claude", "grok"].contains(provider) else { return }
        let token = UUID(); generation = token; agent = provider; message = "Checking your existing account…"
        grokPhase = nil; grokChoice = false
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                if provider == "codex" { try await self.signInCodex(token) }
                else if provider == "grok" { try await self.signInGrok(token) }
                else { try await self.signInClaude(token) }
                guard self.generation == token, !Task.isCancelled else { return }
                self.finish("Signed in. Checking the connection…")
                completed()
            } catch {
                guard self.generation == token, !Task.isCancelled else { return }
                // Deliberately do not expose provider diagnostics or an OAuth URL. Codex's
                // failure names only the step that stopped, so the next test can tell a tool
                // that never started from a browser sign-in that never finished (Nov 15 MacBook).
                self.finish(provider == "codex" ? Self.codexFailureText(error) : provider == "grok" ? Self.grokFailureText(error)
                    : "Claude sign-in was not confirmed. Complete the official Claude Code setup (claude auth login --claudeai), then Check again. No API fallback is used.")
            }
        }
    }
    func cancel() {
        guard agent != nil else { return }
        generation = UUID(); operation?.cancel(); operation = nil
        let old = channel, id = loginID
        channel = nil; loginID = nil; loginEvents.removeAll(); agent = nil
        // Grok: what Cancel leaves depends on whether `grok login` had started (it empties Grok's
        // saved sign-in the moment it starts).
        switch grokPhase {
        case .loginStarted?: message = Self.grokCancelledText
        case .choosing?: message = Self.grokKeptText
        case .checking?: message = "Sign-in cancelled. Nothing changed."
        case nil: message = "Sign-in cancelled. Your existing accounts and conversations were not reset."
        }
        grokPhase = nil; grokChoice = false
        let waiter = grokChoiceWaiter; grokChoiceWaiter = nil; waiter?.resume(returning: false)
        // Cancel the provider's pending browser login before closing its owned
        // process. A short bound prevents an unresponsive tool retaining a task.
        if let old {
            Task { if let id { _ = try? await old.request("account/login/cancel", ["loginId": id], timeout: 2) }; old.close() }
        }
    }
    private func finish(_ text: String) {
        channel?.close(); channel = nil; loginID = nil; loginEvents.removeAll()
        agent = nil; operation = nil; message = text
        grokPhase = nil; grokChoice = false
    }
    /// Where a Codex sign-in stopped. Only the step is shown, never provider output.
    enum CodexStep: Error, Equatable { case launch, handshake, loginStart, browser, closed, timedOut, notConfirmed }
    nonisolated static func codexFailureText(_ error: Error) -> String {
        switch error as? CodexStep {
        case .launch?: return "Silkwire couldn't start Codex on this Mac. Try again; if it keeps happening, reinstall Codex from Teammates."
        case .handshake?, .loginStart?, .closed?: return "Codex stopped before ChatGPT sign-in could finish. Try again."
        case .browser?: return "Silkwire couldn't open your browser for ChatGPT sign-in. Try again."
        case .timedOut?: return "ChatGPT sign-in timed out. Try again when you're ready to finish it in your browser."
        default: return "ChatGPT didn't confirm the sign-in. Try again, and finish signing in in the browser window that opens."
        }
    }
    private func signInCodex(_ token: UUID) async throws {
        do { try await signInCodexInApp(token) }
        catch let step as CodexStep where [.launch, .handshake, .loginStart, .closed].contains(step) {
            // Silkwire's in-app sign-in failed before the browser step. Fall back to the
            // official `codex login`, the command that did sign Jason in on a fresh Mac
            // (Nov 15). It opens the browser itself; Silkwire only checks the result.
            try check(token)
            try await signInCodexWithCLI(token, original: step)
        }
    }
    private func signInCodexWithCLI(_ token: UUID, original: CodexStep) async throws {
        let folder: URL
        do { folder = try directory ?? nativeProviderDirectory("Codex") } catch { throw original }
        if (try? await codexCLISignedIn(folder)) == true { return }
        message = "Finish signing in to ChatGPT in your browser. Silkwire is waiting for Codex to confirm."
        let result: NativeProcessResult
        do { result = try await NativeProcess.run(executable: codex, arguments: ["login"], directory: folder, environment: nativeProviderEnvironment(executable: codex), timeoutSeconds: loginTimeout, outputLimit: 128_000) }
        catch { throw original }
        try check(token)
        guard result.exitCode == 0, try await codexCLISignedIn(folder) else { throw CodexStep.notConfirmed }
    }
    /// `codex login status` exits 0 and names ChatGPT only for a subscription sign-in.
    private func codexCLISignedIn(_ folder: URL) async throws -> Bool {
        let result = try await NativeProcess.run(executable: codex, arguments: ["login", "status"], directory: folder, environment: nativeProviderEnvironment(executable: codex), timeoutSeconds: 15, outputLimit: 16_000)
        return Self.codexStatusIsChatGPT(exitCode: result.exitCode, output: result.stdout + "\n" + result.stderr)
    }
    nonisolated static func codexStatusIsChatGPT(exitCode: Int32, output: String) -> Bool {
        exitCode == 0 && output.range(of: "chatgpt", options: .caseInsensitive) != nil && output.range(of: "not logged in", options: .caseInsensitive) == nil
    }
    private func signInCodexInApp(_ token: UUID) async throws {
        let rpc: NativeCodexRPC
        do { rpc = try NativeCodexRPC(executable: codex, directory: try directory ?? nativeProviderDirectory("Codex"), onEvent: { [weak self] event in
            guard let self, self.generation == token, event["method"] as? String == "account/login/completed",
                  let params = event["params"] as? [String: Any], let id = params["loginId"] as? String, id.utf8.count <= 256,
                  let success = params["success"] as? Bool, self.loginEvents.count < 8 else { return }
            self.loginEvents[id] = success
        }, onClose: { _ in }) } catch { throw CodexStep.launch }
        channel = rpc
        do {
            _ = try await rpc.request("initialize", ["clientInfo": ["name": "silkwire_signin", "version": "0.1.0"], "capabilities": [:]])
            try check(token); try rpc.write(["method": "initialized"])
            if try await chatGPTAccount(rpc) { return }
        } catch is CancellationError { throw CancellationError() } catch { throw rpc.closed ? CodexStep.closed : CodexStep.handshake }
        try check(token)
        let login: [String: Any]
        do { login = try await rpc.request("account/login/start", ["type": "chatgpt"]) }
        catch { throw rpc.closed ? CodexStep.closed : CodexStep.loginStart }
        // Cancel even if the returned URL is malformed/untrusted.
        if let id = login["loginId"] as? String, !id.isEmpty, id.utf8.count <= 256 { loginID = id }
        guard login["type"] as? String == "chatgpt", let id = loginID,
              let raw = login["authUrl"] as? String, let url = Self.validatedOpenAIURL(raw) else {
            if let id = loginID { _ = try? await rpc.request("account/login/cancel", ["loginId": id], timeout: 2) }
            throw CodexStep.loginStart
        }
        try check(token)
        guard openBrowser(url) else { _ = try? await rpc.request("account/login/cancel", ["loginId": id], timeout: 2); throw CodexStep.browser }
        message = "Finish signing in to ChatGPT in your browser. Silkwire is waiting for the official Codex confirmation."
        let deadline = Date().addingTimeInterval(loginTimeout)
        while Date() < deadline {
            try check(token)
            if let success = loginEvents[id] {
                guard success, try await chatGPTAccount(rpc) else { throw CodexStep.notConfirmed }
                return
            }
            // After the browser opened, a closed tool means the sign-in didn't finish; don't
            // fall back to a second browser sign-in.
            guard !rpc.closed else { throw CodexStep.notConfirmed }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        _ = try? await rpc.request("account/login/cancel", ["loginId": id], timeout: 2)
        throw CodexStep.timedOut
    }
    private func chatGPTAccount(_ rpc: NativeCodexRPC) async throws -> Bool {
        let result = try await rpc.request("account/read", ["refreshToken": false])
        return (result["account"] as? [String: Any])?["type"] as? String == "chatgpt"
    }
    private func check(_ token: UUID) throws {
        guard generation == token, !Task.isCancelled else { throw CancellationError() }
    }
    // MARK: Grok (grok-parity-1)

    /// Where a Grok sign-in stopped. Only the step is shown, never Grok's own output or address.
    /// `launch` is before `grok login` ran; `browser`, `timedOut` and `notConfirmed` are after, when
    /// Grok had already emptied its saved sign-in, so those say the person is signed out.
    enum GrokStep: Error, Equatable { case missing, checkFailed, launch, browser, timedOut, notConfirmed }
    nonisolated static let grokCouldNotCheckText = "Couldn't check your Grok sign-in. Try again."
    nonisolated static let grokReplaceWarning = "Signing in again signs you out of Grok in every app on this Mac, including Grok in Silkwire."
    nonisolated static let grokCancelledText = "Sign-in cancelled. You're signed out of Grok on this Mac. You can sign in again any time."
    nonisolated static let grokKeptText = "Kept your Grok sign-in. Nothing changed."
    nonisolated static func grokFailureText(_ error: Error) -> String {
        switch error as? GrokStep {
        case .missing?: return "Grok isn't on this Mac yet. Install it, then sign in."
        case .checkFailed?: return grokCouldNotCheckText
        case .launch?: return "Silkwire couldn't start Grok's sign-in on this Mac. Try again."
        case .browser?: return "Silkwire couldn't open your browser for Grok sign-in. You're signed out of Grok on this Mac. Try again."
        case .timedOut?: return "Grok sign-in timed out. You're signed out of Grok on this Mac. Try again when you're ready to finish it in your browser."
        default: return "Grok didn't confirm the sign-in. You're signed out of Grok on this Mac. Try again, and finish signing in in the browser window that opens."
        }
    }
    /// Continue at the warning: sign in again. Only the person's own choice gets here.
    func continueGrokSignIn() {
        guard grokChoice, let waiter = grokChoiceWaiter else { return }
        grokChoiceWaiter = nil; grokChoice = false
        waiter.resume(returning: true)
    }
    /// The official Grok sign-in, the same one `grok login --oauth` gives in Terminal (and what
    /// handoffs/claude/grok-signin.command ran): Grok opens auth.x.ai in the browser and waits on
    /// a 127.0.0.1 callback, then saves its sign-in in ~/.grok/auth.json, where the helper's
    /// cached_token step (rooms, usage) reads it.
    /// grok 1.0.104 empties auth.json the moment its login starts, signing the person out of Grok
    /// in every app on this Mac, so (Codex review, Dec 5):
    /// - the login starts by itself only when the saved-login check clearly says nobody is signed in;
    /// - a saved sign-in Grok accepts is used as it is (no browser, nothing changes);
    /// - a saved sign-in Grok refuses waits on the warning: Continue signs in again, Cancel keeps it;
    /// - a check that couldn't tell (unreadable file, helper timeout, any error) stops with
    ///   "Couldn't check your Grok sign-in. Try again." and starts nothing.
    /// Cancel stops `grok login` (its whole process group). No other provider is touched.
    private func signInGrok(_ token: UUID) async throws {
        let grok = grokOverride ?? ProviderPaths.grok
        guard ProviderPaths.isExecutable(grok) else { throw GrokStep.missing }
        let configuration = grokCheck ?? .official
        grokPhase = .checking
        message = "Checking for an existing Grok sign-in…"
        switch await configuration.signInCheck() {
        case .confirmed: return
        case .couldNotCheck: try check(token); throw GrokStep.checkFailed
        case .noSavedLogin: break
        case .savedNotAccepted:
            try check(token)
            grokPhase = .choosing; message = Self.grokReplaceWarning; grokChoice = true
            let signInAgain = await withCheckedContinuation { grokChoiceWaiter = $0 }
            // Cancel resumed it with false and already said what happened.
            guard signInAgain else { throw CancellationError() }
        }
        try check(token)
        let folder: URL
        do { folder = try directory ?? nativeProviderDirectory("Grok") } catch { throw GrokStep.launch }
        message = "Finish signing in to Grok in your browser. Silkwire is waiting for Grok to confirm."
        grokPhase = .loginStarted
        var output = "", opened = false, browserFailed = false
        let result: NativeProcessResult
        do {
            result = try await NativeProcess.run(executable: grok, arguments: ["--no-auto-update", "login", "--oauth"], directory: folder,
                                                 environment: nativeProviderEnvironment(executable: grok), timeoutSeconds: loginTimeout, outputLimit: 128_000,
                                                 onStdout: { [weak self] data in
                guard !opened, output.utf8.count < 64_000 else { return }
                output += String(decoding: data, as: UTF8.self)
                // Grok prints this only when it couldn't open the browser itself; open it for it.
                // Only whole lines count, so a half-printed address is never opened.
                guard let end = output.lastIndex(of: "\n") else { return }
                if let url = Self.grokFallbackURL(in: String(output[..<end])) {
                    opened = true
                    if self?.openBrowser(url) != true { browserFailed = true }
                }
            })
        } catch is CancellationError { throw CancellationError()
        } catch where NativeProcess.isTimeout(error) { throw GrokStep.timedOut
        } catch { throw GrokStep.launch }
        try check(token)
        if browserFailed && result.exitCode != 0 { throw GrokStep.browser }
        guard result.exitCode == 0, await configuration.signInCheck() == .confirmed else { throw GrokStep.notConfirmed }
    }

    private func claudeAccount(_ folder: URL) async throws -> Bool {
        let result = try await NativeProcess.run(executable: claude, arguments: ["auth", "status"], directory: folder, environment: nativeProviderEnvironment(executable: claude), timeoutSeconds: 10, outputLimit: 64_000)
        guard !result.truncated, result.exitCode == 0,
              let json = (try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8))) as? [String: Any] else { return false }
        return json["loggedIn"] as? Bool == true && json["authMethod"] as? String == "claude.ai"
    }
    private func signInClaude(_ token: UUID) async throws {
        let folder = try directory ?? nativeProviderDirectory("Claude")
        if try await claudeAccount(folder) { return }
        try check(token)
        message = "Complete the official Claude Code browser sign-in. If no browser opens, cancel and use claude auth login --claudeai, then Check again."
        let result = try await NativeProcess.run(executable: claude, arguments: ["auth", "login", "--claudeai"], directory: folder, environment: nativeProviderEnvironment(executable: claude), timeoutSeconds: loginTimeout, outputLimit: 128_000)
        try check(token)
        guard result.exitCode == 0, !result.truncated, try await claudeAccount(folder) else { throw nativeFailure("Claude did not confirm subscription sign-in.") }
    }
}
