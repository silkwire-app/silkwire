import Foundation
import Darwin

/// "Install for me" for Claude Code, Codex and Grok (grok-parity-1), from setup's Accounts step.
///
/// Silkwire runs only the company's own installer script, fetched from the exact
/// address that company's setup page gives, the same way that page tells people to
/// run it in Terminal (`curl … | bash` / `| sh`): the script is piped to the shell.
/// Nothing runs until the person presses Install on the consent screen. No sudo, no
/// administrator password, and the script is never edited. Afterwards Silkwire looks
/// for the tool through the same discovery Connections uses (`ProviderPaths`), which
/// searches ~/.local/bin even when the app was opened from the Dock.
struct ConnectorInstallPlan: Equatable, Identifiable {
    let provider: String
    let tool: String
    let command: String
    let company: String
    /// The address the company's own setup page tells people to use.
    let url: URL
    /// That address's host and the company's download server it redirects to.
    let hosts: Set<String>
    /// The shell the company's page pipes the script into.
    let interpreter: String
    /// What the company's script writes, in plain words, for the consent screen.
    let writes: [String]
    let shellProfile: String
    let updates: String
    let terms: String
    var id: String { provider }

    static let claude = ConnectorInstallPlan(
        provider: "claude", tool: "Claude Code", command: "claude", company: "Anthropic",
        url: URL(string: "https://claude.ai/install.sh")!, hosts: ["claude.ai", "downloads.claude.ai"], interpreter: "/bin/bash",
        writes: ["~/.local/bin/claude: the claude command", "~/.local/share/claude: Claude Code's installed versions", "~/.claude: Claude Code's settings and a downloads folder"],
        shellProfile: "Anthropic's download script doesn't edit your shell profile itself. Its last step, \"claude install\", sets up the launcher and shell integration, which may add a line to your shell profile.",
        updates: "Claude Code keeps itself up to date after this.",
        terms: "Anthropic's terms apply to Claude Code.")

    static func codex(shell: String) -> ConnectorInstallPlan {
        ConnectorInstallPlan(
            provider: "codex", tool: "Codex", command: "codex", company: "OpenAI",
            url: URL(string: "https://chatgpt.com/codex/install.sh")!, hosts: ["chatgpt.com", "releases.openai.com"], interpreter: "/bin/sh",
            writes: ["~/.local/bin/codex and ~/.local/bin/codex-code-mode-host: the codex command", "~/.codex/packages: Codex's installed versions"],
            shellProfile: "OpenAI's installer adds a few lines to \(profile(forShell: shell)) so Terminal can find codex. They're marked \"Codex installer\".",
            updates: "To update Codex later, OpenAI's setup page says to run the same installer again.",
            terms: "OpenAI's terms apply to Codex.")
    }
    /// grok-parity-1: Grok Build's official installer, the one docs.x.ai and Enjoy run
    /// (`curl -fsSL https://x.ai/cli/install.sh | bash`). Read Dec 5 (sha256 0ce70941…): it downloads
    /// grok from x.ai/cli (falling back to storage.googleapis.com), keeps versions in
    /// ~/.grok/downloads, links ~/.grok/bin/grok and ~/.grok/bin/agent, writes completions and
    /// ~/.grok/config.toml, and adds ~/.grok/bin to the shell's rc file. No sudo.
    static func grok(shell: String) -> ConnectorInstallPlan {
        ConnectorInstallPlan(
            provider: "grok", tool: "Grok", command: "grok", company: "SpaceXSI",
            url: URL(string: "https://x.ai/cli/install.sh")!, hosts: ["x.ai"], interpreter: "/bin/bash",
            writes: ["~/.grok/bin/grok and ~/.grok/bin/agent: the grok command", "~/.grok/downloads: Grok's installed versions",
                     "~/.grok/completions and ~/.grok/config.toml: shell completions and Grok's settings"],
            shellProfile: "SpaceXSI's installer adds a line to \(rcFile(forShell: shell)) so Terminal can find grok in ~/.grok/bin.",
            updates: "To update Grok later, run the same installer again (or grok update).",
            terms: "SpaceXSI's terms apply to Grok.")
    }
    /// The rc file Grok's script edits for this login shell (none for other shells).
    static func rcFile(forShell shell: String) -> String {
        switch URL(fileURLWithPath: shell).lastPathComponent {
        case "zsh": return "~/.zshrc"
        case "bash": return "~/.bashrc"
        case "fish": return "~/.config/fish/config.fish"
        default: return "your shell's settings file"
        }
    }
    /// The profile OpenAI's script picks for this login shell.
    static func profile(forShell shell: String) -> String {
        switch URL(fileURLWithPath: shell).lastPathComponent {
        case "zsh": return "~/.zprofile"
        case "bash": return "~/.bash_profile"
        default: return "~/.profile"
        }
    }
    static func official(_ provider: String, shell: String = ConnectorInstaller.loginShell) -> ConnectorInstallPlan? {
        provider == "claude" ? .claude : provider == "codex" ? .codex(shell: shell) : provider == "grok" ? .grok(shell: shell) : nil
    }

    /// An address may be used only if it is HTTPS on one of this plan's hosts, with
    /// no user name, password or unusual port.
    func permits(_ url: URL?) -> Bool {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(), hosts.contains(host),
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443 else { return false }
        return true
    }
}

/// What a download returned.
struct InstallScriptDownload { var data: Data; var finalURL: URL; var status: Int }

enum ConnectorInstallState: Equatable {
    case idle
    /// The consent screen is showing. Nothing has been downloaded or run.
    case consent
    case downloading
    /// The script is running. `output` is its latest line, exactly as printed.
    case running(output: String, started: Date)
    /// Cancel or the deadline asked the installer to stop, and its process hasn't
    /// exited yet. Nothing new can start until it has.
    case stopping
    case cancelled
    /// The real error text: what the download or the installer itself reported.
    case failed(String)
    /// Found by discovery afterwards, at this path.
    case installed(String)
    /// Discovery found the command when Install was pressed (or while downloading),
    /// so the installer wasn't run. Only the file at this path is known: it may be
    /// left from an interrupted install, so this is never called a confirmed install.
    case alreadyInstalled(String)

    var isActive: Bool { switch self { case .downloading, .running, .stopping: return true; default: return false } }
    var isFailure: Bool { if case .failed = self { return true }; return false }
}

@MainActor final class ConnectorInstaller: ObservableObject {
    typealias Fetch = (URL, ConnectorInstallPlan) async throws -> InstallScriptDownload

    @Published private(set) var states: [String: ConnectorInstallState] = [:]
    /// The plan whose consent screen is showing.
    @Published private(set) var consent: ConnectorInstallPlan?
    /// Called once an install finished and discovery found the tool.
    var onInstalled: ((String) -> Void)?

    private let plans: (String) -> ConnectorInstallPlan?
    private let fetch: Fetch
    private let discover: (String) -> String?
    private let home: URL
    private let timeout: Double
    private let refusal: () -> String?
    private var process: NativeProcess?
    private var download: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var ticket = UUID()
    /// The stopped installer's run, and what the row says once its process exits.
    private var stopTicket: UUID?
    private var afterStop: ConnectorInstallState?
    private var tail = ""
    private var workDirectory: URL?

    init(plans: @escaping (String) -> ConnectorInstallPlan? = { ConnectorInstallPlan.official($0) },
         fetch: @escaping Fetch = ConnectorInstaller.officialDownload,
         discover: @escaping (String) -> String? = { ProviderPaths.discover($0 == "codex" ? .codex : $0 == "grok" ? .grok : .claude).executable },
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         timeout: Double = 20 * 60,
         refusal: @escaping () -> String? = ConnectorInstaller.environmentRefusal) {
        self.plans = plans; self.fetch = fetch; self.discover = discover; self.home = home; self.timeout = timeout; self.refusal = refusal
    }

    func state(_ provider: String) -> ConnectorInstallState { states[provider] ?? .idle }
    var active: String? { states.first { $0.value.isActive }?.key }

    /// Opens the consent screen. Downloads and runs nothing.
    func request(_ provider: String) {
        guard active == nil, consent == nil, let plan = plans(provider) else { return }
        consent = plan
        states[provider] = .consent
    }
    /// Cancel on the consent screen: nothing was downloaded or run.
    func decline() {
        guard let plan = consent else { return }
        consent = nil
        if states[plan.provider] == .consent { states[plan.provider] = .idle }
    }
    /// Install on the consent screen: the only way an installer starts.
    func confirm() {
        guard let plan = consent else { return }
        consent = nil
        guard active == nil else { states[plan.provider] = .idle; return }
        if let reason = refusal() { states[plan.provider] = .failed(reason); return }
        // The tool may have been installed since the screen opened (in Terminal, or
        // by another app). Look again now, before anything is downloaded.
        if skipIfPresent(plan) { return }
        let token = UUID(); ticket = token; tail = ""
        states[plan.provider] = .downloading
        download = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.fetch(plan.url, plan)
                guard self.ticket == token, !Task.isCancelled else { return }
                if let problem = Self.problem(with: result, plan: plan) { self.finish(plan, .failed(problem)); return }
                // And once more right before the script runs: the download can take a while.
                if self.skipIfPresent(plan) { self.ticket = UUID(); return }
                self.run(plan, script: result.data, token: token)
            } catch {
                guard self.ticket == token, !Task.isCancelled else { return }
                self.finish(plan, .failed("Couldn't download \(plan.company)'s installer from \(plan.url.absoluteString): \(error.localizedDescription)"))
            }
        }
    }
    /// Stops the download or the running installer (its whole process group).
    /// A running installer shows "Stopping…" until its process has exited; only
    /// then can it be tried again.
    func cancel() {
        guard let provider = active, states[provider] != .stopping else { return }
        let token = ticket
        ticket = UUID()
        download?.cancel(); download = nil
        deadline?.cancel(); deadline = nil
        stop(provider, token: token, then: .cancelled)
    }
    /// Asks the installer's process group to stop. If it is still running, the row
    /// stays busy until `exited` reports the process gone.
    private func stop(_ provider: String, token: UUID, then final: ConnectorInstallState) {
        guard let child = process, child.isRunning else {
            process = nil; cleanUp(); states[provider] = final; return
        }
        stopTicket = token; afterStop = final
        states[provider] = .stopping
        child.terminate()
    }

    /// Why a download can't be run, from what was actually received.
    static func problem(with download: InstallScriptDownload, plan: ConnectorInstallPlan) -> String? {
        let host = download.finalURL.host ?? download.finalURL.absoluteString
        guard plan.permits(download.finalURL) else { return "The download ended up at \(download.finalURL.absoluteString), which isn't one of \(plan.company)'s addresses (\(plan.hosts.sorted().joined(separator: ", "))). Nothing was run." }
        guard download.status == 200 else { return "\(host) answered with HTTP \(download.status) instead of the installer. Nothing was run." }
        guard download.data.count <= 2_000_000 else { return "The download from \(host) was larger than an installer script. Nothing was run." }
        guard download.data.starts(with: Data("#!".utf8)) else {
            let start = String(decoding: download.data.prefix(60), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return "The download from \(host) wasn't an installer script (it began \"\(start)\"). Nothing was run."
        }
        return nil
    }

    /// If discovery finds the tool, the installer isn't run: the row says it's
    /// already there and accounts are re-checked.
    private func skipIfPresent(_ plan: ConnectorInstallPlan) -> Bool {
        guard let path = discover(plan.provider) else { return false }
        finish(plan, .alreadyInstalled(path))
        onInstalled?(plan.provider)
        return true
    }

    private func run(_ plan: ConnectorInstallPlan, script: Data, token: UUID) {
        do {
            let directory = SilkwireTemporary.directory.appendingPathComponent("Silkwire-Install-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            workDirectory = directory
            let started = Date()
            states[plan.provider] = .running(output: "Starting \(plan.company)'s installer…", started: started)
            // Ordinary pipe semantics, like `curl … | bash` in Terminal.
            let child = try NativeProcess(executable: plan.interpreter, arguments: [], directory: directory, environment: Self.environment(home: home), standardSignals: true,
                                          stdout: { [weak self] in self?.output($0, plan: plan, token: token) },
                                          stderr: { [weak self] in self?.output($0, plan: plan, token: token) },
                                          onExit: { [weak self] in self?.exited($0, plan: plan, token: token) })
            process = child
            try child.write(script)
            child.closeInput()
            deadline = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((self?.timeout ?? 1) * 1_000_000_000))
                guard let self, !Task.isCancelled, self.ticket == token else { return }
                self.ticket = UUID(); self.deadline = nil
                self.stop(plan.provider, token: token, then: .failed("\(plan.company)'s installer was still running after \(Self.duration(self.timeout)), so Silkwire stopped it. " + ConnectorInstallCopy.leftover(plan) + Self.lastOutput(self.tail)))
            }
        } catch {
            finish(plan, .failed("Couldn't start \(plan.company)'s installer: \(error.localizedDescription)"))
        }
    }
    private func output(_ data: Data, plan: ConnectorInstallPlan, token: UUID) {
        guard ticket == token else { return }
        tail = String((tail + String(decoding: data, as: UTF8.self)).suffix(16_000))
        if case .running(_, let started) = states[plan.provider], let line = Self.lines(tail).last {
            states[plan.provider] = .running(output: line, started: started)
        }
    }
    private func exited(_ code: Int32, plan: ConnectorInstallPlan, token: UUID) {
        if stopTicket == token, let final = afterStop {
            // The stopped installer has now exited: a new install may start.
            stopTicket = nil; afterStop = nil; process = nil
            cleanUp()
            finish(plan, final)
            return
        }
        guard ticket == token else { return }
        ticket = UUID(); process = nil
        deadline?.cancel(); deadline = nil
        cleanUp()
        guard code == 0 else {
            finish(plan, .failed("\(plan.company)'s installer stopped before it finished, with exit code \(code). " + ConnectorInstallCopy.leftover(plan) + Self.lastOutput(tail)))
            return
        }
        guard let path = discover(plan.provider) else {
            finish(plan, .failed("\(plan.company)'s installer ended without reporting an error, but Silkwire couldn't find \(plan.command) in ~/.local/bin or the other places it looks. " + ConnectorInstallCopy.leftover(plan, status: "Silkwire can't use \(plan.tool) until it can find it.") + Self.lastOutput(tail)))
            return
        }
        finish(plan, .installed(path))
        onInstalled?(plan.provider)
    }
    private func finish(_ plan: ConnectorInstallPlan, _ state: ConnectorInstallState) {
        download = nil
        states[plan.provider] = state
    }
    private func cleanUp() {
        if let directory = workDirectory { try? FileManager.default.removeItem(at: directory) }
        workDirectory = nil
    }

    // MARK: Output, environment and download

    /// Lines as printed, without terminal colour codes; carriage-return progress
    /// bars count as separate lines.
    static func lines(_ text: String) -> [String] {
        let plain = text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        return plain.components(separatedBy: CharacterSet(charactersIn: "\r\n")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    static func duration(_ seconds: Double) -> String {
        seconds >= 60 ? "\(Int(seconds / 60)) minute\(Int(seconds / 60) == 1 ? "" : "s")" : "\(Int(seconds.rounded(.up))) second\(Int(seconds.rounded(.up)) == 1 ? "" : "s")"
    }
    static func lastOutput(_ text: String) -> String {
        let last = lines(text).suffix(12).joined(separator: "\n")
        return last.isEmpty ? " The installer printed nothing." : " The installer's last output:\n" + String(last.suffix(2_000))
    }

    /// What the script runs with: the person's home and login shell, the system
    /// tools path, and any proxy settings. The same as a fresh Terminal window
    /// before any shell profile is read; nothing from Silkwire's own environment.
    static func environment(home: URL) -> [String: String] {
        let original = ProcessInfo.processInfo.environment
        var result: [String: String] = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": loginShell, "TERM": "dumb", "NO_COLOR": "1",
                                        "USER": original["USER"] ?? NSUserName(), "LOGNAME": original["LOGNAME"] ?? NSUserName(), "LANG": original["LANG"] ?? "en_US.UTF-8"]
        for key in ["TMPDIR", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "no_proxy", "all_proxy"] {
            if let value = original[key] { result[key] = value }
        }
        return result
    }
    nonisolated static var loginShell: String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell { let value = String(cString: shell); if value.hasPrefix("/") { return value } }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }
    /// Private test builds and root never install anything.
    nonisolated static func environmentRefusal() -> String? {
        if WorkspaceEnvironment.current.agentTest || WorkspaceEnvironment.current.remoteTest { return "Installing is turned off in this private test build. Nothing was downloaded or run." }
        if getuid() == 0 { return "Silkwire doesn't run installers as the administrator (root). Nothing was downloaded or run." }
        return nil
    }

    /// Downloads the script from the plan's own address. Redirects are followed only
    /// to the plan's hosts over HTTPS; anything else stops before a byte is run.
    nonisolated static func officialDownload(_ url: URL, _ plan: ConnectorInstallPlan) async throws -> InstallScriptDownload {
        guard plan.permits(url) else { throw nativeFailure("\(url.absoluteString) isn't one of \(plan.company)'s addresses. Nothing was downloaded.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("Silkwire", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let guardRedirects = InstallRedirectGuard(plan: plan)
        let (data, response) = try await session.data(for: request, delegate: guardRedirects)
        let http = response as? HTTPURLResponse
        if let refused = guardRedirects.refused { return InstallScriptDownload(data: Data(), finalURL: refused, status: http?.statusCode ?? 0) }
        return InstallScriptDownload(data: data, finalURL: response.url ?? url, status: http?.statusCode ?? 0)
    }
}

/// Follows a redirect only to the plan's own HTTPS hosts and remembers any other.
final class InstallRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let plan: ConnectorInstallPlan
    private let lock = NSLock()
    private var refusedURL: URL?
    var refused: URL? { lock.lock(); defer { lock.unlock() }; return refusedURL }
    init(plan: ConnectorInstallPlan) { self.plan = plan }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if plan.permits(request.url) { completionHandler(request); return }
        lock.lock(); refusedURL = request.url; lock.unlock()
        completionHandler(nil)
    }
}

/// Plain words for the Accounts step and the consent screen.
enum ConnectorInstallCopy {
    static func tilde(_ path: String) -> String { path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~") }
    static func consentTitle(_ plan: ConnectorInstallPlan) -> String { "Install \(plan.tool)?" }
    /// The two plain lines at the top of the consent sheet. Everything else is under
    /// "What gets installed?".
    static func consentSummary(_ plan: ConnectorInstallPlan) -> String {
        let updates = plan.provider == "claude" ? "and keeps itself up to date" : "and you update it later by running the same installer again"
        return "Silkwire will run \(plan.company)'s official installer for \(plan.tool). It installs in your home folder, needs no admin password, \(updates)."
    }
    static func consentIntro(_ plan: ConnectorInstallPlan) -> String {
        "Silkwire will run \(plan.company)'s own installer script for \(plan.tool), the same one \(plan.company)'s setup page tells you to paste into Terminal. Silkwire doesn't change it."
    }
    /// After an installer started but didn't finish: where things stand and what to
    /// do next. The command may already exist from a partial run, so this never says
    /// it isn't installed; it says only what Silkwire hasn't confirmed. No success or
    /// account implied, and no cause guessed.
    static func leftover(_ plan: ConnectorInstallPlan, status: String? = nil) -> String {
        (status ?? "Silkwire hasn't confirmed a complete installation.") + " The installer may have already written some files; Silkwire leaves them as they are. Next: choose Try installing again, or use the official installation guide."
    }
    /// Whether the row offers Install for me / Try installing again and the official
    /// guide. After a failed, cancelled or timed-out install a partial command can
    /// be on disk, which turns "Not installed" into "Not checked"; the next step the
    /// message names must still be there.
    static func offersInstall(_ status: SetupAccountStatus, install: ConnectorInstallState) -> Bool {
        status == .notInstalled || install.isFailure || install == .cancelled
    }
    /// Whether the row shows the official installation guide: wherever it offers
    /// install, and after Silkwire found a command and skipped the installer (Try
    /// installing again would only skip again, so the guide is the next step).
    static func offersGuide(_ status: SetupAccountStatus, install: ConnectorInstallState) -> Bool {
        if case .alreadyInstalled = install { return true }
        return offersInstall(status, install: install)
    }
    static func noAdmin(_ plan: ConnectorInstallPlan) -> String {
        "It installs into your home folder only. No administrator password; Silkwire never uses sudo. \(plan.updates)"
    }
    static func line(_ state: ConnectorInstallState, plan: ConnectorInstallPlan) -> String? {
        switch state {
        case .idle, .consent: return nil
        case .downloading: return "Downloading \(plan.company)'s installer from \(plan.url.host ?? plan.url.absoluteString)…"
        case .running(let output, _): return "Running \(plan.company)'s installer: \(output)"
        case .stopping: return "Stopping \(plan.company)'s installer… You can try again once it has stopped."
        case .cancelled: return "Install cancelled. " + leftover(plan)
        case .failed(let text): return text
        case .installed(let path): return "Installed \(plan.command) at \(tilde(path))."
        case .alreadyInstalled(let path): return "Silkwire found \(plan.command) at \(tilde(path)) and didn't run the installer. Installation hasn't been confirmed. If \(plan.command) doesn't work, use the official installation guide."
        }
    }
}
