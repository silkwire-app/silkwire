import Foundation
import Darwin

/// Install for me. Every installer here is a FAKE script, fetched from a FAKE
/// address by a FAKE download, running with a FAKE home folder. Nothing touches the
/// network, the real home folder or a real Anthropic/OpenAI installer.
@main struct ConnectorInstallTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func settle(_ seconds: Double = 8, _ predicate: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if predicate() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
            return predicate()
        }
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-install-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let realHome = FileManager.default.homeDirectoryForCurrentUser

        // MARK: The official plans (data only; nothing is fetched)
        let claude = ConnectorInstallPlan.claude, codex = ConnectorInstallPlan.codex(shell: "/bin/zsh")
        check(claude.url.absoluteString == "https://claude.ai/install.sh" && claude.company == "Anthropic" && claude.interpreter == "/bin/bash", "Claude Code: Anthropic's documented address, piped to bash as its page says")
        check(codex.url.absoluteString == "https://chatgpt.com/codex/install.sh" && codex.company == "OpenAI" && codex.interpreter == "/bin/sh", "Codex: OpenAI's documented address, piped to sh as its page says")
        check(claude.writes.contains { $0.hasPrefix("~/.local/bin/claude") } && claude.writes.contains { $0.hasPrefix("~/.local/share/claude") }, "Claude Code consent lists the folders it writes")
        check(codex.writes.contains { $0.hasPrefix("~/.local/bin/codex") } && codex.writes.contains { $0.hasPrefix("~/.codex") }, "Codex consent lists the folders it writes")
        check(codex.shellProfile.contains("~/.zprofile") && ConnectorInstallPlan.codex(shell: "/bin/bash").shellProfile.contains("~/.bash_profile") && ConnectorInstallPlan.codex(shell: "/usr/local/bin/fish").shellProfile.contains("~/.profile"), "Codex consent names the profile its installer edits for the person's shell")
        check(claude.shellProfile.contains("shell profile"), "Claude Code consent says what it does and doesn't do to the shell profile")
        check(ConnectorInstallPlan.official("eve") == nil, "OpenClaw has no Install for me")
        for good in ["https://claude.ai/install.sh", "https://downloads.claude.ai/claude-code-releases/bootstrap.sh"] { check(claude.permits(URL(string: good)), "allowed for Claude Code: \(good)") }
        for bad in ["http://claude.ai/install.sh", "https://claude.ai.evil.test/install.sh", "https://evil.test/install.sh", "https://fixture@example.com/install.sh", "https://claude.ai:444/install.sh", "https://chatgpt.com/codex/install.sh", "file:///tmp/install.sh"] {
            check(!claude.permits(URL(string: bad)), "refused for Claude Code: \(bad)")
        }
        check(codex.permits(URL(string: "https://releases.openai.com/codex/install.sh")) && !codex.permits(URL(string: "https://claude.ai/install.sh")), "Codex follows only OpenAI's hosts")
        do {
            _ = try await ConnectorInstaller.officialDownload(URL(string: "https://evil.test/install.sh")!, claude)
            check(false, "a non-official address is refused before any download")
        } catch { check(error.localizedDescription.contains("isn't one of Anthropic's addresses"), "a non-official address is refused before any download") }

        // Downloads that must never run.
        let script = Data("#!/bin/sh\necho hi\n".utf8)
        check(ConnectorInstaller.problem(with: InstallScriptDownload(data: script, finalURL: claude.url, status: 200), plan: claude) == nil, "a script from the official address with HTTP 200 may run")
        check(ConnectorInstaller.problem(with: InstallScriptDownload(data: script, finalURL: claude.url, status: 403), plan: claude)?.contains("HTTP 403 instead of the installer. Nothing was run.") == true, "an HTTP error is reported as received, and nothing runs")
        check(ConnectorInstaller.problem(with: InstallScriptDownload(data: Data("<!doctype html><title>Blocked</title>".utf8), finalURL: claude.url, status: 200), plan: claude)?.contains("wasn't an installer script (it began \"<!doctype html>") == true, "a web page instead of a script is reported with what it began with, and nothing runs")
        check(ConnectorInstaller.problem(with: InstallScriptDownload(data: script, finalURL: URL(string: "https://evil.test/x.sh")!, status: 200), plan: claude)?.contains("isn't one of Anthropic's addresses") == true, "a redirect off Anthropic's hosts is refused, and nothing runs")

        // Wording: runs the company's own installer; never claims approval.
        for plan in [claude, codex] {
            let words = [ConnectorInstallCopy.consentTitle(plan), ConnectorInstallCopy.consentIntro(plan), ConnectorInstallCopy.noAdmin(plan), plan.shellProfile, plan.updates, plan.terms]
                + [ConnectorInstallState.downloading, .running(output: "x", started: Date()), .cancelled, .installed("/x")].compactMap { ConnectorInstallCopy.line($0, plan: plan) }
            let text = words.joined(separator: " ").lowercased()
            check(!["approv", "endors", "partner", "certif", "authoriz", "official partner"].contains { text.contains($0) }, "\(plan.tool): no claim that \(plan.company) approves Silkwire")
            check(ConnectorInstallCopy.consentIntro(plan).contains("\(plan.company)'s own installer script") && ConnectorInstallCopy.consentIntro(plan).contains("doesn't change it"), "\(plan.tool): says it runs \(plan.company)'s own installer, unchanged")
            check(ConnectorInstallCopy.noAdmin(plan).contains("No administrator password") && ConnectorInstallCopy.noAdmin(plan).contains("never uses sudo"), "\(plan.tool): no admin password, no sudo")
        }

        // MARK: A fake installer through the real process runner
        let fixtureURL = URL(string: "https://installer.fixture.invalid/install.sh")!
        func fakePlan(_ provider: String) -> ConnectorInstallPlan {
            ConnectorInstallPlan(provider: provider, tool: provider == "codex" ? "Codex" : "Claude Code", command: provider, company: "Fixture Co",
                                 url: fixtureURL, hosts: ["installer.fixture.invalid"], interpreter: "/bin/bash",
                                 writes: ["~/.local/bin/\(provider)"], shellProfile: "none", updates: "", terms: "")
        }
        final class Fixture {
            var fetched: [URL] = []
            var scripts: [String: String] = [:]
            var fetchError: Error?
            var fetchDelay: Double = 0
            var status = 200
        }
        func makeInstaller(_ fixture: Fixture, home: URL, timeout: Double = 30, refusal: String? = nil) -> ConnectorInstaller {
            ConnectorInstaller(plans: { ["claude", "codex"].contains($0) ? fakePlan($0) : nil },
                               fetch: { url, plan in
                                   fixture.fetched.append(url)
                                   if fixture.fetchDelay > 0 { try await Task.sleep(nanoseconds: UInt64(fixture.fetchDelay * 1_000_000_000)) }
                                   if let error = fixture.fetchError { throw error }
                                   return InstallScriptDownload(data: Data((fixture.scripts[plan.provider] ?? "").utf8), finalURL: url, status: fixture.status)
                               },
                               discover: { provider in
                                   ProviderPaths.discover(provider == "codex" ? .codex : .claude, locations: .init(home: home, path: "", systemBins: [], extraBins: [], childDirectories: { _ in [] })).executable
                               },
                               home: home, timeout: timeout, refusal: { refusal })
        }
        func freshHome(_ name: String) throws -> URL {
            let home = base.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            return home
        }
        let installs = #"""
#!/bin/bash
echo "Fake installer starting"
env > "$HOME/env.txt"
id -u > "$HOME/uid.txt"
sleep 0.4
mkdir -p "$HOME/.local/bin"
printf '#!/bin/sh\necho fake\n' > "$HOME/.local/bin/$TOOL"
chmod +x "$HOME/.local/bin/$TOOL"
printf 'Installed \033[32mfake\033[0m tool\n'
"""#

        // MARK: Consent required
        do {
            let home = try freshHome("consent"), fixture = Fixture()
            fixture.scripts["claude"] = "#!/bin/bash\ntouch \"$HOME/ran\"\n"
            let installer = makeInstaller(fixture, home: home)
            installer.confirm()
            check(fixture.fetched.isEmpty && installer.state("claude") == .idle, "consent: Install without a consent screen does nothing")
            installer.request("claude")
            check(installer.consent?.provider == "claude" && installer.state("claude") == .consent, "consent: Install for me opens the consent screen")
            try await Task.sleep(nanoseconds: 300_000_000)
            check(fixture.fetched.isEmpty && !FileManager.default.fileExists(atPath: home.appendingPathComponent("ran").path), "consent: while it shows, nothing is downloaded or run")
            installer.decline()
            try await Task.sleep(nanoseconds: 300_000_000)
            check(installer.consent == nil && installer.state("claude") == .idle && fixture.fetched.isEmpty && !FileManager.default.fileExists(atPath: home.appendingPathComponent("ran").path), "consent: Cancel downloads and runs nothing")
            installer.request("eve")
            check(installer.consent == nil, "consent: OpenClaw has no install")
            let refused = makeInstaller(fixture, home: home, refusal: "Installing is turned off in this private test build. Nothing was downloaded or run.")
            refused.request("claude"); refused.confirm()
            check(refused.state("claude") == .failed("Installing is turned off in this private test build. Nothing was downloaded or run.") && fixture.fetched.isEmpty, "consent: a private test build refuses even after Install, downloading nothing")
        }

        // MARK: Success, then the automatic re-check
        for provider in ["claude", "codex"] {
            let home = try freshHome("success-\(provider)"), fixture = Fixture()
            fixture.scripts[provider] = installs.replacingOccurrences(of: "$TOOL", with: provider)
            let installer = makeInstaller(fixture, home: home)
            var refreshes = 0, installed: [String] = []
            let accounts = SetupAccounts(connector: FakeInstallConnector(), installed: { _ in installer.state(provider) != .idle && ProviderPaths.discover(provider == "codex" ? .codex : .claude, locations: .init(home: home, path: "", systemBins: [], extraBins: [], childDirectories: { _ in [] })).executable != nil }, refresh: { refreshes += 1; return true })
            installer.onInstalled = { installed.append($0); accounts.checkSoon(loading: false) }
            let missing = ConnectionDetail(agent: provider, installed: false, signedIn: false, account: "", model: "", effort: "", speed: "", permissions: "", usage: [], models: [], note: nil, checkedAt: Date(), accountStatus: nil)
            check(accounts.status(provider, details: [missing], loading: false) == .notInstalled, "\(provider): starts Not installed")
            installer.request(provider); installer.confirm()
            check(installer.state(provider) == .downloading || installer.state(provider).isActive, "\(provider): Install starts the download")
            let sawProgress = await settle { if case .running(let line, _) = installer.state(provider) { return line == "Fake installer starting" }; return false }
            check(sawProgress, "\(provider): progress shows the installer's own latest line")
            let done = await settle { !installer.state(provider).isActive }
            let path = home.appendingPathComponent(".local/bin/\(provider)").path
            check(done && installer.state(provider) == .installed(path), "\(provider): success, found at ~/.local/bin by discovery with no PATH")
            check(fixture.fetched == [fixtureURL], "\(provider): only the plan's own address was downloaded, once")
            check(installed == [provider] && refreshes == 1, "\(provider): success triggers one automatic account re-check")
            check(accounts.status(provider, details: [missing], loading: false) == .notChecked, "\(provider): the stale 'missing' reading gives way to the installed tool")
            let env = (try? String(contentsOf: home.appendingPathComponent("env.txt"), encoding: .utf8)) ?? ""
            check(env.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin\n") && env.contains("HOME=\(home.path)\n") && !env.contains("SILKWIRE") && !env.contains("DYLD_"), "\(provider): installer runs like a fresh Terminal: system PATH, the home folder, nothing from Silkwire")
            check((try? String(contentsOf: home.appendingPathComponent("uid.txt"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) != "0", "\(provider): installer doesn't run as root")
            check(!FileManager.default.fileExists(atPath: realHome.appendingPathComponent(".local/bin/fake-never-\(UUID())").path), "\(provider): the real home folder isn't the fixture")
        }
        do {
            let home = try freshHome("colour"), fixture = Fixture()
            fixture.scripts["claude"] = "#!/bin/bash\nprintf 'step one\\r\\033[31mred error\\033[0m\\n'\nexit 3\n"
            let installer = makeInstaller(fixture, home: home)
            installer.request("claude"); installer.confirm()
            _ = await settle { !installer.state("claude").isActive }
            check(installer.state("claude") == .failed("Fixture Co's installer stopped before it finished, with exit code 3. " + ConnectorInstallCopy.leftover(fakePlan("claude")) + " The installer's last output:\nstep one\nred error"), "output: colour codes stripped, carriage-return lines kept, exact text")
        }

        // MARK: Failure shows the real message
        do {
            let home = try freshHome("failure"), fixture = Fixture()
            fixture.scripts["codex"] = "#!/bin/bash\necho 'Downloading codex-package-aarch64-apple-darwin.tar.gz'\necho 'curl: (22) The requested URL returned error: 403' >&2\nexit 22\n"
            let installer = makeInstaller(fixture, home: home)
            var installed = 0; installer.onInstalled = { _ in installed += 1 }
            installer.request("codex"); installer.confirm()
            _ = await settle { !installer.state("codex").isActive }
            let partial22 = "Fixture Co's installer stopped before it finished, with exit code 22. Silkwire hasn't confirmed a complete installation. The installer may have already written some files; Silkwire leaves them as they are. Next: choose Try installing again, or use the official installation guide. The installer's last output:\nDownloading codex-package-aarch64-apple-darwin.tar.gz\ncurl: (22) The requested URL returned error: 403"
            check(installer.state("codex") == .failed(partial22), "failure: exit code and the installer's own words, nothing guessed")
            check(installed == 0, "failure: no re-check is claimed")
            fixture.scripts["codex"] = "#!/bin/bash\nexit 7\n"
            installer.request("codex"); installer.confirm()
            _ = await settle { !installer.state("codex").isActive }
            check(installer.state("codex") == .failed("Fixture Co's installer stopped before it finished, with exit code 7. " + ConnectorInstallCopy.leftover(fakePlan("codex")) + " The installer printed nothing."), "failure: a silent failure says it printed nothing")
            fixture.scripts["codex"] = "#!/bin/bash\necho 'All done'\n"
            installer.request("codex"); installer.confirm()
            _ = await settle { !installer.state("codex").isActive }
            let notFound = "Fixture Co's installer ended without reporting an error, but Silkwire couldn't find codex in ~/.local/bin or the other places it looks. Silkwire can't use Codex until it can find it. The installer may have already written some files; Silkwire leaves them as they are. Next: choose Try installing again, or use the official installation guide. The installer's last output:\nAll done"
            check(installer.state("codex") == .failed(notFound) && installed == 0, "failure: success without the tool on disk is reported as exactly that")
            fixture.fetchError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [NSLocalizedDescriptionKey: "The Internet connection appears to be offline."])
            installer.request("codex"); installer.confirm()
            _ = await settle { !installer.state("codex").isActive }
            check(installer.state("codex") == .failed("Couldn't download Fixture Co's installer from \(fixtureURL.absoluteString): The Internet connection appears to be offline."), "failure: a download error is shown in the system's own words")
            fixture.fetchError = nil; fixture.status = 403; fixture.scripts["codex"] = "#!/bin/bash\ntouch \"$HOME/ran\"\n"
            installer.request("codex"); installer.confirm()
            _ = await settle { !installer.state("codex").isActive }
            try await Task.sleep(nanoseconds: 200_000_000)
            check(installer.state("codex") == .failed("installer.fixture.invalid answered with HTTP 403 instead of the installer. Nothing was run.") && !FileManager.default.fileExists(atPath: home.appendingPathComponent("ran").path), "failure: an HTTP error runs nothing")
            fixture.status = 200
            let slow = makeInstaller(fixture, home: home, timeout: 0.5)
            fixture.scripts["codex"] = "#!/bin/bash\necho waiting\nsleep 30\n"
            slow.request("codex"); slow.confirm()
            _ = await settle { !slow.state("codex").isActive }
            let deadlineText = "Fixture Co's installer was still running after 1 second, so Silkwire stopped it. Silkwire hasn't confirmed a complete installation. The installer may have already written some files; Silkwire leaves them as they are. Next: choose Try installing again, or use the official installation guide. The installer's last output:\nwaiting"
            check(slow.state("codex") == .failed(deadlineText), "failure: a stuck installer is stopped at the deadline and says so")
        }

        // MARK: Looks again right before running (Codex review, point 1)
        do {
            func placeTool(_ provider: String, in home: URL) {
                let bin = home.appendingPathComponent(".local/bin")
                try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
                try? "#!/bin/sh\n".write(to: bin.appendingPathComponent(provider), atomically: true, encoding: .utf8)
                chmod(bin.appendingPathComponent(provider).path, 0o755)
            }
            // Installed in Terminal while the consent screen was open.
            let home = try freshHome("appeared-during-consent"), fixture = Fixture()
            fixture.scripts["claude"] = "#!/bin/bash\ntouch \"$HOME/ran\"\n"
            let installer = makeInstaller(fixture, home: home)
            var installed: [String] = []; installer.onInstalled = { installed.append($0) }
            installer.request("claude")
            check(installer.consent?.provider == "claude", "already there: the consent screen opens while the tool is missing")
            placeTool("claude", in: home)
            installer.confirm()
            try await Task.sleep(nanoseconds: 300_000_000)
            let path = home.appendingPathComponent(".local/bin/claude").path
            check(fixture.fetched.isEmpty && !FileManager.default.fileExists(atPath: home.appendingPathComponent("ran").path), "already there: a tool that appeared during consent means nothing is downloaded or run")
            check(installer.state("claude") == .alreadyInstalled(path) && installer.active == nil, "already there: the row says Silkwire found it and didn't run the installer")
            check(installed == ["claude"], "already there: accounts are re-checked once")
            check(ConnectorInstallCopy.line(.alreadyInstalled("/opt/fixture/claude"), plan: claude) == "Silkwire found claude at /opt/fixture/claude and didn't run the installer. Installation hasn't been confirmed. If claude doesn't work, use the official installation guide.", "already there: says only what Silkwire found, that the installer wasn't run, and that installation isn't confirmed")
            check(ConnectorInstallCopy.line(.alreadyInstalled(path), plan: claude)?.lowercased().contains("already installed") == false, "already there: finding a file isn't called an install")

            // Installed while Silkwire was still downloading the script.
            let home2 = try freshHome("appeared-during-download"), fixture2 = Fixture()
            fixture2.scripts["codex"] = "#!/bin/bash\ntouch \"$HOME/ran\"\n"
            fixture2.fetchDelay = 0.5
            let installer2 = makeInstaller(fixture2, home: home2)
            var installed2: [String] = []; installer2.onInstalled = { installed2.append($0) }
            installer2.request("codex"); installer2.confirm()
            try await Task.sleep(nanoseconds: 100_000_000)
            check(installer2.state("codex") == .downloading, "already there: still missing at Install, so the download starts")
            placeTool("codex", in: home2)
            _ = await settle { !installer2.state("codex").isActive }
            try await Task.sleep(nanoseconds: 300_000_000)
            check(fixture2.fetched == [fixtureURL] && !FileManager.default.fileExists(atPath: home2.appendingPathComponent("ran").path), "already there: a tool that appeared during the download stops the script from running")
            check(installer2.state("codex") == .alreadyInstalled(home2.appendingPathComponent(".local/bin/codex").path) && installed2 == ["codex"], "already there: the row says so and accounts are re-checked once")
        }

        // MARK: Partial install wording (Eve, via Codex review point 3)
        do {
            // Every way an installer can start and then not install the tool.
            let fixture = Fixture(), plan = fakePlan("claude")
            var endings: [(String, String)] = []
            for (label, body) in [("exit 1 partway", "echo 'Downloading claude 2.1.0'\nmkdir -p \"$HOME/.local/share/claude\"\necho 'Checksum mismatch' >&2\nexit 1"),
                                  ("exit 0 without the tool", "mkdir -p \"$HOME/.local/share/claude\"\necho 'Setup complete'")] {
                let home = try freshHome("partial-\(endings.count)")
                fixture.scripts["claude"] = "#!/bin/bash\n" + body + "\n"
                let installer = makeInstaller(fixture, home: home)
                installer.request("claude"); installer.confirm()
                _ = await settle { !installer.state("claude").isActive }
                if case .failed(let text) = installer.state("claude") { endings.append((label, text)) } else { check(false, "partial: \(label) ends as a failure") }
                check(FileManager.default.fileExists(atPath: home.appendingPathComponent(".local/share/claude").path), "partial: \(label): what the installer wrote is left in place")
            }
            do {
                let home = try freshHome("partial-deadline")
                fixture.scripts["claude"] = "#!/bin/bash\necho 'Fetching'\nsleep 30\n"
                let installer = makeInstaller(fixture, home: home, timeout: 0.4)
                installer.request("claude"); installer.confirm()
                _ = await settle { !installer.state("claude").isActive }
                if case .failed(let text) = installer.state("claude") { endings.append(("stopped at the deadline", text)) } else { check(false, "partial: the deadline ends as a failure") }
            }
            endings.append(("cancelled", ConnectorInstallCopy.line(.cancelled, plan: plan) ?? ""))
            check(endings.count == 4, "partial: all four endings were produced")
            for (label, text) in endings {
                // Only the sentences before the installer's own output are Silkwire's words.
                let words = (text.components(separatedBy: " The installer's last output:").first ?? text).components(separatedBy: " The installer printed nothing.").first ?? text
                let lower = words.lowercased()
                check(words.contains("Silkwire hasn't confirmed a complete installation.") || words.contains("Silkwire can't use Claude Code until it can find it."), "partial: \(label): says plainly what Silkwire hasn't confirmed")
                check(!lower.contains("isn't installed") && !lower.contains("not installed"), "partial: \(label): doesn't claim it isn't installed")
                check(words.contains("may have already written some files; Silkwire leaves them as they are."), "partial: \(label): says what may be left behind, and that Silkwire leaves it")
                check(words.contains("Next: choose Try installing again, or use the official installation guide."), "partial: \(label): says what to do next, naming the real button and link")
                check(!["success", "is complete", "completed", "install complete", "installation complete", "installed at", "installer finished", "almost", "nearly", "is installed", "was installed", "is ready", "all set"].contains { lower.contains($0) }, "partial: \(label): nothing implies it worked")
                check(!["you didn't", "you did not", "your fault", "you must", "you need to", "you should", "check your", "make sure you", "wrong", "mistake", "incorrect", "invalid", "error on your"].contains { lower.contains($0) }, "partial: \(label): no blame on the person")
            }
            check(endings.first?.1.contains("The installer's last output:\nDownloading claude 2.1.0\nChecksum mismatch") == true, "partial: the installer's own words still follow, unchanged")
            check(endings.dropFirst().first?.1.contains("The installer's last output:\nSetup complete") == true, "partial: an installer claiming success is quoted, not repeated as Silkwire's own claim")
        }

        // MARK: Failed, cancelled, timed out: the command present and absent (Codex re-review of 89e5938)
        do {
            let confirmedLine = "Silkwire hasn't confirmed a complete installation. The installer may have already written some files; Silkwire leaves them as they are. Next: choose Try installing again, or use the official installation guide."
            let placeTool = "mkdir -p \"$HOME/.local/bin\"\nprintf '#!/bin/sh\\necho partial\\n' > \"$HOME/.local/bin/claude\"\nchmod +x \"$HOME/.local/bin/claude\"\n"
            let missing = ConnectionDetail(agent: "claude", installed: false, signedIn: false, account: "", model: "", effort: "", speed: "", permissions: "", usage: [], models: [], note: nil, checkedAt: Date(), accountStatus: nil)
            for ending in ["failed", "cancelled", "timed out"] {
                for present in [true, false] {
                    let label = "\(ending), command \(present ? "present" : "absent")"
                    let home = try freshHome("unconfirmed-\(ending.replacingOccurrences(of: " ", with: "-"))-\(present)"), fixture = Fixture()
                    let tail = ending == "failed" ? "echo 'Verifying checksum'\nexit 1\n" : "echo started\nsleep 30\n"
                    fixture.scripts["claude"] = "#!/bin/bash\n" + (present ? placeTool : "") + tail
                    let installer = makeInstaller(fixture, home: home, timeout: ending == "timed out" ? 0.6 : 30)
                    var installed = 0; installer.onInstalled = { _ in installed += 1 }
                    installer.request("claude"); installer.confirm()
                    if ending == "cancelled" {
                        let started = await settle { if case .running(let line, _) = installer.state("claude") { return line == "started" }; return false }
                        check(started, "unconfirmed: \(label): the installer was running before Cancel")
                        installer.cancel()
                        check(installer.state("claude") == .stopping, "unconfirmed: \(label): Cancel still waits for the installer to exit")
                    }
                    _ = await settle(10) { !installer.state("claude").isActive }
                    let tool = home.appendingPathComponent(".local/bin/claude").path
                    check(FileManager.default.isExecutableFile(atPath: tool) == present, "unconfirmed: \(label): the fixture really has the command \(present ? "on disk" : "missing")")
                    let text = ConnectorInstallCopy.line(installer.state("claude"), plan: fakePlan("claude")) ?? ""
                    let status: String
                    switch ending {
                    case "failed": status = "Fixture Co's installer stopped before it finished, with exit code 1. "
                    case "cancelled": status = "Install cancelled. "
                    default: status = "Fixture Co's installer was still running after 1 second, so Silkwire stopped it. "
                    }
                    let output = ending == "failed" ? " The installer's last output:\nVerifying checksum" : ending == "timed out" ? " The installer's last output:\nstarted" : ""
                    check(text == status + confirmedLine + output, "unconfirmed: \(label): keeps its status, then says Silkwire hasn't confirmed a complete installation, the leftover warning and the next step")
                    let lower = text.lowercased()
                    check(!lower.contains("isn't installed") && !lower.contains("not installed"), "unconfirmed: \(label): doesn't claim it isn't installed")
                    check(!["success", "installed at", "already installed", "is installed", "was installed", "is ready", "all set", "signed in", "logged in", "connected", "authenticat", "account is"].contains { lower.contains($0) }, "unconfirmed: \(label): implies neither success nor a signed-in account")
                    check(installed == 0 && installer.state("claude") != .installed(tool) && installer.state("claude") != .alreadyInstalled(tool), "unconfirmed: \(label): no install is recorded and no account re-check is started")
                    // The row status the person sees, from the same discovery in this home.
                    let accounts = SetupAccounts(connector: FakeInstallConnector(), installed: { _ in ProviderPaths.discover(.claude, locations: .init(home: home, path: "", systemBins: [], extraBins: [], childDirectories: { _ in [] })).executable != nil }, refresh: { true })
                    let row = accounts.status("claude", details: [missing], loading: false)
                    check(row == (present ? .notChecked : .notInstalled), "unconfirmed: \(label): the row reads \(present ? "Not checked (a command is on disk)" : "Not installed")")
                    check(ConnectorInstallCopy.offersInstall(row, install: installer.state("claude")), "unconfirmed: \(label): the row still offers Try installing again and the official guide that the message names")

                    // Follow the named next step: Try installing again (Codex receipt F94D1B22).
                    let fetchedBefore = fixture.fetched.count
                    let before = try? Data(contentsOf: URL(fileURLWithPath: tool))
                    installer.request("claude")
                    check(installer.consent?.provider == "claude" && fixture.fetched.count == fetchedBefore, "retry after \(label): Try installing again asks for consent again, downloading nothing yet")
                    installer.confirm()
                    if present {
                        _ = await settle { !installer.state("claude").isActive }
                        try await Task.sleep(nanoseconds: 200_000_000)
                        let retry = ConnectorInstallCopy.line(installer.state("claude"), plan: fakePlan("claude")) ?? ""
                        check(fixture.fetched.count == fetchedBefore && installer.state("claude") == .alreadyInstalled(tool), "retry after \(label): discovery finds the left-over command, so nothing is downloaded or run")
                        check((try? Data(contentsOf: URL(fileURLWithPath: tool))) == before, "retry after \(label): the left-over command is left exactly as it was")
                        check(retry == "Silkwire found claude at \(ConnectorInstallCopy.tilde(tool)) and didn't run the installer. Installation hasn't been confirmed. If claude doesn't work, use the official installation guide.", "retry after \(label): says Silkwire found it and didn't run the installer, keeping the uncertainty")
                        let retryLower = retry.lowercased()
                        check(!["already installed", "success", "is installed", "was installed", "complete", "is ready", "all set", "signed in", "logged in", "connected", "authenticat", "account is"].contains { retryLower.contains($0) }, "retry after \(label): implies neither a complete install nor a signed-in account")
                        check(installed == 1, "retry after \(label): one separate account re-check is started, as after any skip")
                        let rowAfter = accounts.status("claude", details: [missing], loading: false)
                        check(!ConnectorInstallCopy.offersInstall(rowAfter, install: installer.state("claude")) && ConnectorInstallCopy.offersGuide(rowAfter, install: installer.state("claude")), "retry after \(label): the row drops Try installing again (it would only skip again) and keeps the official guide")
                    } else {
                        let ranAgain = await settle { fixture.fetched.count == fetchedBefore + 1 }
                        check(ranAgain, "retry after \(label): with nothing on disk, the installer is downloaded and run again")
                        installer.cancel()
                        _ = await settle(10) { !installer.state("claude").isActive }
                        check(installer.active == nil && installed == 0, "retry after \(label): it ends without an install being recorded")
                    }
                }
            }
            check(!ConnectorInstallCopy.offersInstall(.notChecked, install: .idle) && !ConnectorInstallCopy.offersInstall(.notChecked, install: .installed("/x")) && !ConnectorInstallCopy.offersInstall(.notChecked, install: .alreadyInstalled("/x")) && ConnectorInstallCopy.offersInstall(.notInstalled, install: .idle), "unconfirmed: without a failed install, the row offers install only when the tool is missing (unchanged)")
            check(!ConnectorInstallCopy.offersGuide(.notChecked, install: .idle) && !ConnectorInstallCopy.offersGuide(.signedIn, install: .installed("/x")) && ConnectorInstallCopy.offersGuide(.signedIn, install: .alreadyInstalled("/x")) && ConnectorInstallCopy.offersGuide(.notInstalled, install: .idle), "guide: shown wherever install is offered and after a found-and-skipped command, otherwise unchanged")
        }

        // MARK: Cancel mid-install
        do {
            let home = try freshHome("cancel"), fixture = Fixture()
            fixture.scripts["claude"] = "#!/bin/bash\necho $$ > \"$HOME/pid\"\nsleep 30 &\necho $! > \"$HOME/child\"\necho started\nwait\ntouch \"$HOME/finished\"\n"
            let installer = makeInstaller(fixture, home: home)
            var installed = 0; installer.onInstalled = { _ in installed += 1 }
            installer.request("claude"); installer.confirm()
            let started = await settle { if case .running(let line, _) = installer.state("claude") { return line == "started" }; return false }
            installer.cancel()
            check(started && installer.state("claude") == .stopping, "cancel: Cancel install starts stopping it at once")
            let stopped = await settle(5) { installer.state("claude") == .cancelled }
            check(stopped && installer.active == nil, "cancel: it reads Install cancelled once the installer has exited")
            let pid = pid_t((try? String(contentsOf: home.appendingPathComponent("pid"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
            let child = pid_t((try? String(contentsOf: home.appendingPathComponent("child"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
            let gone = await settle(5) { pid > 0 && child > 0 && kill(pid, 0) != 0 && kill(child, 0) != 0 }
            check(gone, "cancel: the installer and the program it started are both stopped")
            try await Task.sleep(nanoseconds: 300_000_000)
            check(!FileManager.default.fileExists(atPath: home.appendingPathComponent("finished").path) && installer.state("claude") == .cancelled && installed == 0, "cancel: the installer's late exit changes nothing")
            check(ConnectorInstallCopy.line(.cancelled, plan: claude) == "Install cancelled. Silkwire hasn't confirmed a complete installation. The installer may have already written some files; Silkwire leaves them as they are. Next: choose Try installing again, or use the official installation guide.", "cancel: says what isn't confirmed, files already written stay, and what to do next")

            fixture.fetchDelay = 2; fixture.scripts["claude"] = "#!/bin/bash\ntouch \"$HOME/ran-after-cancel\"\n"
            installer.request("claude"); installer.confirm()
            try await Task.sleep(nanoseconds: 200_000_000)
            check(installer.state("claude") == .downloading, "cancel: Cancel is available while downloading")
            installer.cancel()
            try await Task.sleep(nanoseconds: 2_500_000_000)
            check(installer.state("claude") == .cancelled && !FileManager.default.fileExists(atPath: home.appendingPathComponent("ran-after-cancel").path), "cancel: a download cancelled mid-way never runs")
            fixture.fetchDelay = 0
            installer.request("claude")
            check(installer.consent?.provider == "claude", "cancel: Try installing again asks for consent again")
            installer.decline()
        }

        // MARK: Retry waits for the stopped installer to exit (Codex review, point 2)
        let slowToStop = "#!/bin/bash\necho $$ > \"$HOME/pid\"\ntrap 'sleep 1; touch \"$HOME/exited\"; exit 1' TERM\necho started\nwhile true; do sleep 0.1; done\n"
        func pidFile(_ home: URL) -> pid_t { pid_t((try? String(contentsOf: home.appendingPathComponent("pid"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0 }
        do {
            let home = try freshHome("retry-after-cancel"), fixture = Fixture()
            fixture.scripts["claude"] = slowToStop
            let installer = makeInstaller(fixture, home: home)
            installer.request("claude"); installer.confirm()
            let started = await settle { if case .running(let line, _) = installer.state("claude") { return line == "started" }; return false }
            installer.cancel()
            let pid = pidFile(home)
            check(started && pid > 0 && kill(pid, 0) == 0 && installer.state("claude") == .stopping, "retry: right after Cancel the installer is still running and the row says Stopping")
            installer.request("claude")
            check(installer.consent == nil && installer.state("claude") == .stopping, "retry: Try installing again is refused while the old installer is still running")
            installer.request("codex")
            check(installer.consent == nil && installer.state("codex") == .idle, "retry: no other install can start while one is stopping")
            installer.cancel()
            check(installer.state("claude") == .stopping, "retry: a second Cancel while stopping changes nothing")
            check(ConnectorInstallCopy.line(.stopping, plan: claude) == "Stopping Anthropic's installer… You can try again once it has stopped.", "retry: the row says it's stopping and when you can try again")
            var processGoneWhenCancelled = false
            let ended = await settle(8) {
                guard installer.state("claude") == .cancelled else { return false }
                processGoneWhenCancelled = kill(pid, 0) != 0 && FileManager.default.fileExists(atPath: home.appendingPathComponent("exited").path)
                return true
            }
            check(ended && processGoneWhenCancelled, "retry: the row reads Install cancelled only after the old installer has exited")
            installer.request("claude")
            check(installer.consent?.provider == "claude", "retry: once it has exited, Try installing again opens the consent screen")
            installer.decline()
        }
        do {
            let home = try freshHome("retry-after-deadline"), fixture = Fixture()
            fixture.scripts["codex"] = slowToStop
            let installer = makeInstaller(fixture, home: home, timeout: 0.5)
            installer.request("codex"); installer.confirm()
            let stopping = await settle { installer.state("codex") == .stopping }
            let pid = pidFile(home)
            installer.request("codex")
            check(stopping && pid > 0 && kill(pid, 0) == 0 && installer.consent == nil, "retry: after the deadline, Try installing again waits for the old installer to exit")
            let ended = await settle(8) { installer.state("codex").isFailure }
            check(ended && kill(pid, 0) != 0 && FileManager.default.fileExists(atPath: home.appendingPathComponent("exited").path), "retry: the deadline message appears only after the old installer has exited")
            installer.request("codex")
            check(installer.consent?.provider == "codex", "retry: then trying again opens the consent screen")
            installer.decline()
        }

        // MARK: One install at a time
        do {
            let home = try freshHome("one"), fixture = Fixture()
            fixture.scripts["claude"] = "#!/bin/bash\necho busy\nsleep 30\n"
            let installer = makeInstaller(fixture, home: home)
            installer.request("claude"); installer.confirm()
            _ = await settle { installer.state("claude").isActive }
            installer.request("codex")
            check(installer.consent == nil && installer.state("codex") == .idle, "one at a time: no second consent while installing")
            installer.cancel()
        }

        // MARK: ~/.local/bin is found without any PATH (opened from the Dock)
        do {
            let home = try freshHome("dock")
            for tool in ["claude", "codex"] {
                let bin = home.appendingPathComponent(".local/bin"); try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
                try "#!/bin/sh\n".write(to: bin.appendingPathComponent(tool), atomically: true, encoding: .utf8); chmod(bin.appendingPathComponent(tool).path, 0o755)
                for path in ["", "/usr/bin:/bin:/usr/sbin:/sbin"] {
                    let found = ProviderPaths.discover(tool == "codex" ? .codex : .claude, locations: .init(home: home, path: path, systemBins: [], extraBins: [], childDirectories: { _ in [] })).executable
                    check(found == bin.appendingPathComponent(tool).path, "\(tool): ~/.local/bin found with PATH \"\(path)\"")
                }
                let candidates = ProviderPaths.candidates(tool == "codex" ? .codex : .claude, locations: .init(home: realHome, path: ""))
                check(candidates.contains(realHome.appendingPathComponent(".local/bin/\(tool)").path), "\(tool): the app's own search always includes ~/.local/bin, whatever PATH it was given")
            }
        }

        NativeProcess.shutdownOwnedGroups()
        print("\(failures == 0 ? "PASS" : "FAIL"): \(checks - failures)/\(checks) install-for-me checks; fake installers, fake address, fake home only; no download and no real installer")
        if failures > 0 { exit(1) }
    }
}

@MainActor final class FakeInstallConnector: SetupSignInConnector {
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) { (false, "fixture") }
    func cancel() {}
}
