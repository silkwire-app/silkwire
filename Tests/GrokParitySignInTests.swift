import AppKit
import Foundation
import SwiftUI
import Combine
import Darwin

// grok-parity-1, Part B: Grok install and sign-in inside Silkwire. Run with --offscreen.
//   1. The sign-in (NativeProviderSetup "grok"): an existing sign-in needs no browser; a new one
//      runs `grok --no-auto-update login --oauth`, opens only an auth.x.ai address Grok printed,
//      and is confirmed through Grok's own helper (cached_token), never by the login's exit alone.
//      Cancel halfway stops the login's process; retry works; timeouts, a missing grok, and an
//      address on any other host are handled.
//   2. Install plan, discovery (~/.grok/bin), setup copy.
//   3. A fresh Mac user with only Grok: pick Grok (starts nothing) → Install for me → Sign in (cancel
//      once, retry) → finish (addTeammates) → first reply from Grok in the first room. No Terminal.
//      providers-1: driven through setup's model (SetupAccounts), not its screen (CC1's).
//   4. Adding Grok from Settings › Teammates in a library that finished setup with Claude and
//      Codex: rooms aren't reset and nobody else is signed out or reconnected.
// Everything is synthetic: a fake `grok login` script, Silkwire's Grok fixture helper for the
// helper side, a fake installer script, a fake browser. No real account, network or browser.

@MainActor private func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

/// A built-in teammate that counts what happens to it, and replies at once.
@MainActor private final class CountingTeammate: NativeAgentTransport {
    static var connects: [String: Int] = [:], closes: [String: Int] = [:], sends: [String: Int] = [:]
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        Self.connects[agent, default: 0] += 1
        let value = saved ?? ProviderIdentity(id: "synthetic-parity-" + agent); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.sends[agent, default: 0] += 1
        Task { @MainActor in self.eventHandler?(.delta("Reply from " + self.agent)); self.eventHandler?(.finished(status: "completed", message: nil)) }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() { Self.closes[agent, default: 0] += 1 }
    func connectionDetail() async throws -> ConnectionDetail {
        ConnectionDetail(agent: agent, installed: true, signedIn: true, account: "synthetic", model: "Provider default", effort: "Provider default", speed: "Provider default",
                         permissions: "Not checked", usage: [], models: [], note: nil, accountStatus: .confirmed)
    }
}


/// providers-1: setup's account step without its screen (the picker and account cards are CC1's).
/// Use the same production source and copy as Connect. Only the Mac and the tools are fixtures.
@MainActor final class SetupStepHarness {
    let source: StoreProviderSetupSource
    var picked: [String] = []
    init(store: ConversationStore, connector: SetupSignInConnector, installed: @escaping (String) -> Bool, installer: ConnectorInstaller? = nil) {
        source = StoreProviderSetupSource(store: store, connector: connector, installer: installer,
            scanner: { ProviderScan(grok: installed("grok") ? "fixture-grok" : nil) })
        source.detect()
    }
    func status(_ id: String) -> SetupAccountStatus {
        source.accounts.status(id, details: source.store.connectionDetails, loading: source.store.connectionsLoading)
    }
    func card(_ id: String) -> String { ProviderRowCopy.line(.grok, source.state(.grok)) }
    func signIn(_ id: String) { source.connect(.grok) }
}

@main struct GrokParitySignInTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        func spin(_ n: Int = 3) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        func wait(_ seconds: Double = 15, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            return condition()
        }
        /// Runs async work while this (synchronous, run-loop-spinning) test keeps the main queue free:
        /// an `await` in main() itself would resume it on the main queue, where spinning the run
        /// loop no longer runs the app's main-actor tasks.
        func run<T>(_ seconds: Double = 30, _ body: @escaping @MainActor () async -> T) -> T? {
            var out: T?
            Task { @MainActor in out = await body() }
            _ = wait(seconds) { out != nil }
            return out
        }
        let files = FileManager.default
        // Jason's own Grok sign-in file: stat only (inode, size, times), never opened or read.
        let realAuth = String(cString: getpwuid(getuid())!.pointee.pw_dir) + "/.grok/auth.json"
        func realStamp() -> String { var st = stat(); return lstat(realAuth, &st) == 0 ? "ino=\(st.st_ino) size=\(st.st_size) mtime=\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)" : "absent" }
        let realBefore = realStamp()
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("GrokParitySignIn-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        let oldSeat = GrokSeat.current, oldBrief = AgentBriefing.folderOverride, oldSetup = SetupModel.folderOverride
        defer {
            try? files.removeItem(at: base)
            GrokSeat.activate(oldSeat); AgentBriefing.folderOverride = oldBrief; SetupModel.folderOverride = oldSetup; UserIdentity.invalidate()
        }

        // The helper side: Silkwire's own Grok fixture (Tests/Fixtures/grok_helper.py). Its "mode"
        // file stands for Grok's saved sign-in: "authfail" = signed out, "good" = signed in.
        let peer = base.appendingPathComponent("peer"); try files.createDirectory(at: peer, withIntermediateDirectories: true)
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        let helper = peer.appendingPathComponent("grok")
        try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8).replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: helper, atomically: true, encoding: .utf8)
        chmod(helper.path, 0o700)
        let config = try GrokHelperConfiguration.fixture(executable: helper.path, root: peer)
        func helperMode(_ value: String) throws { try value.write(to: peer.appendingPathComponent("mode"), atomically: true, encoding: .utf8) }
        // Grok's saved sign-in file, in the fixture's own Grok home (GROK_HOME of its helper):
        // what the real saved-login check (GrokHelperConfiguration.signInCheck) looks at first.
        let grokHome = peer.appendingPathComponent("home/.grok"); try files.createDirectory(at: grokHome, withIntermediateDirectories: true)
        let authFile = grokHome.appendingPathComponent("auth.json")
        check(config.loginFile.deletingLastPathComponent().resolvingSymlinksInPath().path == grokHome.resolvingSymlinksInPath().path && config.loginFile.lastPathComponent == "auth.json",
              "the fixture's saved-login file is its own home/.grok/auth.json (\(config.loginFile.path) vs \(authFile.path))")
        var savedCount = 0
        /// A saved sign-in, as grok leaves one. Synthetic bytes, never a credential.
        func saveLogin() throws { savedCount += 1; chmod(authFile.path, 0o600); try Data("{\"fixture\":\"saved-login-\(savedCount)\",\"padding\":\"xxxxxxxx\"}".utf8).write(to: authFile) }
        func removeLogin() { chmod(grokHome.path, 0o700); try? files.removeItem(at: authFile) }
        func authBytes() -> Data? { try? Data(contentsOf: authFile) }
        /// What a byte-identical file also keeps: same inode, size and modification time.
        func authStamp() -> String {
            var st = stat(); guard lstat(authFile.path, &st) == 0 else { return "absent" }
            return "ino=\(st.st_ino) size=\(st.st_size) mtime=\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec) mode=\(String(st.st_mode, radix: 8))"
        }
        func helperSignedIn() -> Bool { (try? String(contentsOf: peer.appendingPathComponent("mode"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == "good" }

        // The login side: a stand-in for `grok login --oauth`. It prints what grok 1.0.104 prints
        // when it couldn't open the browser itself, then, by its own mode file: ok (signs in after
        // a moment), hang (waits, like a browser left open), refused (exits 0 but signs no one in),
        // evil (prints an address on another host).
        let state = base.appendingPathComponent("login"); try files.createDirectory(at: state, withIntermediateDirectories: true)
        let loginScript = """
        #!/bin/bash
        S='\(state.path)'
        echo "$*" >> "$S/args"
        echo $$ > "$S/pid"
        m=$(cat "$S/mode")
        # What grok 1.0.104 does the moment its login starts: the saved sign-in becomes "{}".
        printf '{}' > '\(authFile.path)'
        echo "Signing in with Grok..."
        echo
        echo "Open this URL to sign in:"
        if [ "$m" = evil ]; then echo "  https://auth.x.ai.evil.example/oauth2/auth?state=s1"; else echo "  https://auth.x.ai/oauth2/auth?client_id=fixture&state=s1"; fi
        case "$m" in
          ok) sleep 0.4; printf '{"fixture":"signed-in-by-login"}' > '\(authFile.path)'; echo good > '\(peer.path)/mode'; echo "Signed in."; exit 0 ;;
          hang) exec sleep 60 ;;
          refused) exit 0 ;;
          *) exit 1 ;;
        esac
        """
        let login = base.appendingPathComponent("grok-login")
        try loginScript.write(to: login, atomically: true, encoding: .utf8); chmod(login.path, 0o700)
        func loginMode(_ value: String) throws { try value.write(to: state.appendingPathComponent("mode"), atomically: true, encoding: .utf8) }
        func loginRuns() -> [String] { ((try? String(contentsOf: state.appendingPathComponent("args"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        func loginPID() -> pid_t? { (try? String(contentsOf: state.appendingPathComponent("pid"), encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
        func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }
        func resetLogin() { try? files.removeItem(at: state.appendingPathComponent("args")); try? files.removeItem(at: state.appendingPathComponent("pid")) }
        let work = base.appendingPathComponent("work"); try files.createDirectory(at: work, withIntermediateDirectories: true)
        var opened: [URL] = []
        func makeSetup(grok: String? = nil, timeout: Double = 20) -> NativeProviderSetup {
            NativeProviderSetup(grok: grok ?? login.path, grokCheck: config, directory: work, loginTimeout: timeout, openBrowser: { opened.append($0); return true })
        }
        func signIn(_ setup: NativeProviderSetup, seconds: Double = 20) -> (done: Bool, completed: Bool) {
            var completed = false
            setup.signIn("grok") { completed = true }
            let done = wait(seconds) { setup.agent == nil }
            return (done, completed)
        }

        // MARK: 1. The sign-in
        print("== 1. Sign in with Grok")
        do {
            try helperMode("good"); try saveLogin(); try loginMode("ok"); resetLogin(); opened = []
            let setup = makeSetup()
            let result = signIn(setup)
            check(result.done && result.completed, "already signed in: Sign in with Grok confirms through Grok's helper")
            check(loginRuns().isEmpty && opened.isEmpty && !setup.grokChoice, "already signed in: no `grok login`, no browser, no warning")

            // Nobody signed in (no saved-login file): the only case where the login starts by itself.
            try helperMode("authfail"); removeLogin(); try loginMode("ok"); resetLogin(); opened = []
            let fresh = signIn(makeSetup())
            check(fresh.done && fresh.completed, "no saved login: the login runs and Grok's helper confirms the new sign-in")
            check(loginRuns() == ["--no-auto-update login --oauth"], "the login is exactly `grok --no-auto-update login --oauth` (got \(loginRuns()))")
            check(opened.map(\.absoluteString) == ["https://auth.x.ai/oauth2/auth?client_id=fixture&state=s1"], "the auth.x.ai address Grok printed opens once in the browser")

            // Cancel halfway, then retry with the same object.
            try helperMode("authfail"); removeLogin(); try loginMode("hang"); resetLogin(); opened = []
            let again = makeSetup()
            var completedEarly = false
            again.signIn("grok") { completedEarly = true }
            check(wait { again.agent == "grok" && loginPID() != nil && !opened.isEmpty }, "halfway: the login is waiting for the browser")
            let pid = loginPID() ?? -1
            check(pid > 0 && alive(pid), "halfway: the login process is running")
            again.cancel()
            check(again.agent == nil && !completedEarly, "cancel: the sign-in ends and is not confirmed")
            check(again.message == "Sign-in cancelled. You're signed out of Grok on this Mac. You can sign in again any time.", "cancel after the login started: says you're signed out of Grok on this Mac (got \(again.message))")
            check(wait(5) { !alive(pid) }, "cancel: the login process is gone")
            check(!helperSignedIn() && authBytes() == Data("{}".utf8), "cancel: Grok has no sign-in afterwards (auth.json is {} as grok left it)")
            try loginMode("ok"); resetLogin(); opened = []
            let retry = signIn(again)
            check(retry.done && retry.completed && helperSignedIn(), "retry after cancel: the same sign-in works ({} counts as nobody signed in)")

            try helperMode("authfail"); removeLogin(); try loginMode("refused"); resetLogin()
            let refused = makeSetup(); let r = signIn(refused)
            check(r.done && !r.completed && refused.message == NativeProviderSetup.grokFailureText(NativeProviderSetup.GrokStep.notConfirmed), "a login that exits 0 but leaves no sign-in is not confirmed")
            check(refused.message.contains("You're signed out of Grok on this Mac"), "…and says the person is now signed out of Grok")

            try helperMode("authfail"); removeLogin(); try loginMode("hang"); resetLogin()
            let slow = makeSetup(timeout: 1.5); let s = signIn(slow)
            check(s.done && !s.completed && slow.message == NativeProviderSetup.grokFailureText(NativeProviderSetup.GrokStep.timedOut), "a login left too long times out with a plain reason")
            let slowPID = loginPID() ?? -1
            check(slowPID > 0 && wait(5) { !alive(slowPID) }, "timeout: the login process is gone")

            try helperMode("authfail"); removeLogin(); try loginMode("evil"); resetLogin(); opened = []
            let evil = makeSetup(); let e = signIn(evil)
            check(e.done && !e.completed && opened.isEmpty, "an address on any other host is never opened")
            check(NativeProviderSetup.validatedGrokURL("https://auth.x.ai/x") != nil && NativeProviderSetup.validatedGrokURL("http://auth.x.ai/x") == nil
                  && NativeProviderSetup.validatedGrokURL("https://auth.x.ai:8443/x") == nil && NativeProviderSetup.validatedGrokURL("https://user@auth.x.ai/x") == nil
                  && NativeProviderSetup.validatedGrokURL("https://x.ai/x") == nil, "only https://auth.x.ai on the standard port opens")

            // The real check's answers, file first, then Grok's helper.
            try helperMode("good"); try saveLogin()
            check(run { await config.signInCheck() } == .confirmed, "signInCheck: saved login, helper accepts it → confirmed")
            try helperMode("authfail")
            check(run { await config.signInCheck() } == .savedNotAccepted, "signInCheck: saved login, helper refuses it (expired) → savedNotAccepted")
            try helperMode("badversion")
            check(run { await config.signInCheck() } == .couldNotCheck, "signInCheck: saved login, helper didn't start → couldNotCheck")
            removeLogin()
            check(run { await config.signInCheck() } == .noSavedLogin, "signInCheck: no auth.json → noSavedLogin (the helper isn't asked)")
            try Data("{}".utf8).write(to: authFile)
            check(run { await config.signInCheck() } == .noSavedLogin, "signInCheck: auth.json is {} (what a cancelled login leaves) → noSavedLogin")
            try helperMode("authfail"); removeLogin()
            let none = makeSetup(grok: base.appendingPathComponent("no-grok").path); let n = signIn(none)
            check(n.done && !n.completed && none.message == NativeProviderSetup.grokFailureText(NativeProviderSetup.GrokStep.missing), "no grok: says to install it first")
            check(!NativeProviderSetup.grokFailureText(NativeProviderSetup.GrokStep.notConfirmed).contains("http"), "failure text never carries an address")
        }

        // MARK: 2. Install plan, discovery, copy
        print("== 2. Install plan and copy")
        do {
            let plan = ConnectorInstallPlan.official("grok", shell: "/bin/zsh")
            check(plan?.url.absoluteString == "https://x.ai/cli/install.sh" && plan?.interpreter == "/bin/bash" && plan?.company == "SpaceXSI", "Grok's plan is SpaceXSI's official installer, run with bash")
            check(plan?.permits(URL(string: "https://x.ai/cli/install.sh")) == true && plan?.permits(URL(string: "http://x.ai/cli/install.sh")) == false
                  && plan?.permits(URL(string: "https://x.ai.evil.example/cli/install.sh")) == false, "the script is accepted only over HTTPS from x.ai")
            check(plan?.shellProfile.contains("~/.zshrc") == true && plan?.writes.joined().contains("~/.grok/bin") == true, "consent names the rc file and ~/.grok/bin")
            check(ConnectorInstallPlan.official("grok", shell: "/bin/bash")?.shellProfile.contains("~/.bashrc") == true, "bash users are told ~/.bashrc")
            let home = base.appendingPathComponent("discover-home")
            let place = ProviderPaths.Locations(home: home, path: "/usr/bin:/bin", systemBins: [])
            check(ProviderPaths.discover(.grok, locations: place).executable == nil, "no grok before install")
            try files.createDirectory(at: home.appendingPathComponent(".grok/bin"), withIntermediateDirectories: true)
            try files.copyItem(at: login, to: home.appendingPathComponent(".grok/bin/grok"))
            check(ProviderPaths.discover(.grok, locations: place).executable == home.appendingPathComponent(".grok/bin/grok").path, "Silkwire finds grok in ~/.grok/bin, where the official installer puts it, with a Dock-style PATH")
            check(SetupAccounts.providers.contains("grok") && SetupProvider.allCases.contains(.grok), "Grok is a setup provider that signs in from setup's model")
            // providers-1: the picker's Grok card (SetupTeammate.all, SetupCopy.teamBadge) is CC1's screen; its
            // checks move with it. Reported, not run here.
            print("INFO picker card checks (SetupTeammate.all has grok: \(SetupTeammate.all.map(\.id).contains("grok")); badge \(SetupCopy.teamBadge("grok", status: .notInstalled).text)) belong to CC1's picker")
            check(SetupAccountCopy.button(.signedOut, provider: "grok") == "Sign in to Grok" && SetupAccounts.notConfirmed("grok") == "Grok sign-in was not confirmed.", "Grok's sign-in button and failure line")
            check(SetupAccountCopy.requirement("grok").contains("No API keys"), "Grok's requirement says no API keys")
            check(GrokConnectionSetup.signInCommand == "grok --no-auto-update login --oauth", "the sign-in Silkwire runs is the documented one")
            check(!GrokConnectionSetup.signInPreparation.contains("Nothing else is signed out") && GrokConnectionSetup.signInPreparation.contains("signs you out of Grok in every app on this Mac"),
                  "the help text no longer says \"Nothing else is signed out\"; it says signing in again signs you out of Grok everywhere on this Mac")
            let sources = (try? files.contentsOfDirectory(atPath: "Sources/Silkwire")) ?? []
            let claims = sources.filter { (try? String(contentsOfFile: "Sources/Silkwire/" + $0, encoding: .utf8))?.contains("Nothing else is signed out") == true }
            check(!sources.isEmpty && claims.isEmpty, "no Silkwire source still says \"Nothing else is signed out\" (found in \(claims))")
        }

        // MARK: 3. A fresh Mac user with only Grok
        // providers-1: the setup screen is CC1's, so this drives the model it keeps (SetupAccounts),
        // the installer and the store calls setup's finish makes (addTeammates + createProject).
        print("== 3. Fresh user, only Grok, no Terminal (setup model, no setup screen)")
        do {
            let root = base.appendingPathComponent("fresh/Library"); try files.createDirectory(at: root, withIntermediateDirectories: true)
            AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
            SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
            UserIdentity.invalidate(); SetupModel.shared.reload()
            GrokSeat.activate(GrokTeammatePreferences())
            let home = base.appendingPathComponent("fresh/home"); try files.createDirectory(at: home, withIntermediateDirectories: true)
            let installedGrok = home.appendingPathComponent(".grok/bin/grok")
            // The fake official installer: what x.ai/cli/install.sh leaves behind, the grok command in ~/.grok/bin.
            let installerScript = "#!/bin/bash\nset -e\nmkdir -p \"$HOME/.grok/bin\"\ncp '\(login.path)' \"$HOME/.grok/bin/grok\"\nchmod 755 \"$HOME/.grok/bin/grok\"\necho \"Grok installed to $HOME/.grok/bin/grok\"\n"
            var fetched: [URL] = []
            let installer = ConnectorInstaller(fetch: { url, _ in fetched.append(url); return InstallScriptDownload(data: Data(installerScript.utf8), finalURL: url, status: 200) },
                                               discover: { $0 == "grok" && files.isExecutableFile(atPath: installedGrok.path) ? installedGrok.path : nil },
                                               home: home, refusal: { nil })
            try helperMode("authfail"); removeLogin(); try loginMode("hang"); resetLogin(); opened = []
            CountingTeammate.connects = [:]

            let env = WorkspaceEnvironment(staging: true, library: root)
            let store = ConversationStore(directory: root, transportFactory: { agent, _ in
                agent == "grok" ? NativeGrokTransport(configuration: config) as NativeAgentTransport : CountingTeammate(agent)
            }, environment: env, workspaceSandbox: env, sqlite: false)
            defer { store.shutdown() }
            check(store.storageError == nil && SetupModel.shared.shouldAutoPresent(store), "a brand-new library opens and setup offers itself")
            let scanHome = ProviderPaths.Locations(home: home, path: "", systemBins: [], extraBins: [], childDirectories: { _ in [] })
            check(store.providerState(.grok, scan: ProviderScan.scan(locations: scanHome)) == .notFound, "a fresh Mac: Grok is not found and not added")
            let harness = SetupStepHarness(store: store, connector: NativeSetupSignIn(make: { makeSetup(grok: installedGrok.path) }),
                                           installed: { $0 == "grok" ? files.isExecutableFile(atPath: installedGrok.path) : false }, installer: installer)
            // Selection: the picker only remembers the pick. Nothing starts.
            harness.picked = ["grok"]; spin(6)
            check(loginRuns().isEmpty && opened.isEmpty && fetched.isEmpty && CountingTeammate.connects.isEmpty
                  && store.usageBook.lastAttempt == nil && !store.usageLoading && store.connectionsAsked.isEmpty && !store.isTeammateAdded("grok"),
                  "picking Grok starts nothing: no install, sign-in, check, connection or usage read, and Grok isn't added")
            check(harness.status("grok") == .notInstalled, "accounts step: Grok shows Not installed")

            harness.source.connect(.grok); spin()
            check(installer.consent?.provider == "grok" && fetched.isEmpty, "Install for me asks first; nothing is fetched before Install")
            harness.source.confirmInstall()
            check(wait(30) { harness.status("grok") == .notChecked }, "Install for me: SpaceXSI's installer ran and Silkwire found grok in ~/.grok/bin")
            check(fetched.map(\.absoluteString) == ["https://x.ai/cli/install.sh"], "the installer came from https://x.ai/cli/install.sh only")
            check(loginRuns().isEmpty && opened.isEmpty, "installing didn't start a sign-in")

            // Cancel halfway, retry without restarting setup.
            harness.signIn("grok")
            check(wait { if case .signingIn = harness.status("grok") { return !opened.isEmpty }; return false }, "Sign in to Grok: the browser opens and setup waits")
            let pid = loginPID() ?? -1
            harness.source.cancel(.grok); spin(4)
            check(harness.status("grok") == .cancelled, "cancel halfway: Grok shows Cancelled")
            check(harness.card("grok") == "Sign-in cancelled. You're signed out of Grok on this Mac. You can sign in again any time.", "cancel halfway: the card says you're signed out of Grok on this Mac (got \(harness.card("grok")))")
            check(wait(5) { !alive(pid) }, "cancel halfway: the login process is gone")
            check(!store.usageKnowsConnected("grok") && !UsageRow.rows(store.usageBook, connected: { store.usageKnowsConnected($0) }, added: { store.isTeammateAdded($0) }, now: Date()).contains { $0.provider.id == "spacexsi" }, "cancel halfway: no Grok usage row")
            try loginMode("ok"); resetLogin(); opened = []
            harness.signIn("grok")
            check(wait(25) { harness.status("grok") == .signedIn }, "retry: Grok signs in without restarting setup (got \(harness.status("grok")))")
            check(opened.count == 1 && loginRuns() == ["--no-auto-update login --oauth"], "retry: one browser sign-in, the official login")
            check(store.usageBook.lastAttempt == nil && CountingTeammate.connects.isEmpty, "signing in sent nothing and read no usage")

            check(wait { harness.source.state(.grok).isReady && store.isTeammateAdded("grok") }, "confirmation adds Grok and makes it ready")
            check(store.startFirstChat(seats: harness.source.state(.grok).readySeats, recipients: ["grok"]), "Start chatting with Grok without a project")
            check(store.preferences.grok.created && store.activeProject?.participants == ["grok"] && store.addedTeammates == ["grok"], "Grok is a teammate and the first Project's only member; nobody else is added")
            check(wait(20) { !store.connecting && store.seats["grok"]?.state == "connected" }, "Grok connects in the first room")
            store.setDraft("Hello Grok", for: store.conversation.id)
            store.send()
            check(wait(20) { !store.busy && store.conversation.messages.contains { $0.author == store.preferences.grok.name && $0.state == "completed" } }, "first reply from Grok, without Terminal")
            check(CountingTeammate.connects.isEmpty, "no other teammate was started")
        }

        // MARK: 4. Adding Grok from Settings › Teammates
        print("== 4. Add Grok from Teammates")
        do {
            CountingTeammate.connects = [:]; CountingTeammate.closes = [:]
            GrokSeat.activate(GrokTeammatePreferences())
            let root = base.appendingPathComponent("existing/Library"); try files.createDirectory(at: root, withIntermediateDirectories: true)
            AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
            var project = Project(); project.name = "Existing"; project.participants = ["claude", "codex"]; project.autoPlaceholder = false
            var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"; room.roomMembers = ["claude", "codex"]; room.recipient = "team"
            room.messages = (0..<40).map { Message(author: $0 % 2 == 0 ? "Avery" : "Claude", text: "EARLIER-\($0)", state: $0 % 2 == 0 ? "sent" : "completed") }
            var side = Conversation(); side.projectID = project.id; side.title = "Codex · one on one"; side.focusedAgent = "codex"; side.recipient = "codex"; side.roomMembers = ["codex"]
            side.messages = [Message(author: "Avery", text: "SIDE-0", state: "sent")]
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, side], projects: [project], preferences: WorkspacePreferences())
            workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            let env = WorkspaceEnvironment(staging: true, library: root)
            let store = ConversationStore(directory: root, transportFactory: { agent, _ in
                agent == "grok" ? NativeGrokTransport(configuration: config) as NativeAgentTransport : CountingTeammate(agent)
            }, environment: env, workspaceSandbox: env, sqlite: false)
            defer { store.shutdown() }
            _ = run { await store.start(); return true }
            check(wait(20) { !store.connecting && store.seats["claude"]?.state == "connected" && store.seats["codex"]?.state == "connected" }, "Claude and Codex are connected before Grok is added")
            let before = store.conversations.map { ($0.id, $0.messages.count, $0.roomMembers) }
            let connectsBefore = CountingTeammate.connects, closesBefore = CountingTeammate.closes
            check(!UsageRow.rows(store.usageBook, connected: { store.usageKnowsConnected($0) }, now: Date()).contains { $0.provider.id == "spacexsi" }, "no Grok usage row before Grok is added")

            // What Add teammate › Grok does: the card creates the Grok teammate; its Sign in with
            // Grok calls the same NativeProviderSetup Teammates owns. Render that card once.
            let settingsSetup = makeSetup(), settingsInstaller = ConnectorInstaller(refusal: { nil })
            let card = NSHostingView(rootView: GrokConnectionCard(store: store, signIn: settingsSetup, installer: settingsInstaller).frame(width: 560))
            card.frame = NSRect(x: 0, y: 0, width: 560, height: 600); card.layoutSubtreeIfNeeded()
            check(card.fittingSize.height > 100, "the Teammates Grok card draws with its sign-in row")
            check(store.createGrokTeammate(name: "Grok"), "Create Grok teammate")
            try helperMode("authfail"); removeLogin(); try loginMode("hang"); resetLogin(); opened = []
            settingsSetup.signIn("grok") { store.refreshConnections() }
            check(wait { settingsSetup.agent == "grok" && !opened.isEmpty }, "Teammates: Sign in with Grok opens the browser")
            settingsSetup.cancel()
            check(wait(5) { loginPID().map { !alive($0) } ?? false } && !helperSignedIn(), "Teammates: cancel stops the login")
            try loginMode("ok"); resetLogin()
            let added = signIn(settingsSetup)
            check(added.done && added.completed, "Teammates: retry signs Grok in")
            spin(10)
            let after = store.conversations.map { ($0.id, $0.messages.count, $0.roomMembers) }
            var same = after.count == before.count
            for (a, b) in zip(after, before) where a.0 != b.0 || a.1 != b.1 || a.2 != b.2 { same = false }
            check(same, "rooms are not reset: same rooms, messages and members")
            check(CountingTeammate.closes == closesBefore && store.seats["claude"]?.state == "connected" && store.seats["codex"]?.state == "connected", "nobody else is signed out or disconnected")
            check(CountingTeammate.connects == connectsBefore, "nobody else is reconnected")
            check(store.addGrokToProject(project.id), "Grok joins the Project when asked")
        }

        // MARK: 5–7. Codex review (Dec 5): the saved-login check never leads to a surprise sign-out
        let couldNot = "Couldn't check your Grok sign-in. Try again."
        let warning = "Signing in again signs you out of Grok in every app on this Mac, including Grok in Silkwire."
        let signedOut = "Sign-in cancelled. You're signed out of Grok on this Mac. You can sign in again any time."
        let kept = "Kept your Grok sign-in. Nothing changed."
        check(NativeProviderSetup.grokCouldNotCheckText == couldNot && NativeProviderSetup.grokReplaceWarning == warning
              && NativeProviderSetup.grokCancelledText == signedOut && NativeProviderSetup.grokKeptText == kept, "the four texts are exactly the brief's")
        /// Nothing happened to Grok's sign-in: no login ran, no browser, and auth.json is byte-identical
        /// (and keeps its inode, size and modification time).
        func untouched(_ bytes: Data?, _ stamp: String) -> Bool { loginRuns().isEmpty && opened.isEmpty && authBytes() == bytes && authStamp() == stamp }

        print("== 5. The real saved-login check (shared by setup and Teammates)")
        do {
            // Permission denied on the saved-login file. The helper would refuse the login (authfail),
            // which is what used to start `grok login`: the file check must stop it first.
            try helperMode("authfail"); try saveLogin(); try loginMode("ok"); resetLogin(); opened = []
            let bytes = authBytes()
            chmod(authFile.path, 0o000); let stamp = authStamp()
            check(authBytes() == nil, "permission denied: auth.json really can't be read")
            check(run { await config.signInCheck() } == .couldNotCheck, "permission denied on auth.json: the real check says couldNotCheck")
            let denied = makeSetup(); let d = signIn(denied)
            check(d.done && !d.completed && denied.message == couldNot, "permission denied: \"\(couldNot)\" (got \(denied.message))")
            check(!denied.grokChoice && loginRuns().isEmpty && opened.isEmpty, "permission denied: no sign-in starts, no warning")
            let stampAfter = authStamp(); chmod(authFile.path, 0o600)
            check(stampAfter == stamp && authBytes() == bytes, "permission denied: auth.json byte-identical")

            // Permission denied on the folder that holds it.
            resetLogin(); opened = []
            let folderBytes = authBytes(); chmod(grokHome.path, 0o000)
            check(run { await config.signInCheck() } == .couldNotCheck, "permission denied on ~/.grok: couldNotCheck")
            let folder = makeSetup(); let f = signIn(folder)
            chmod(grokHome.path, 0o700)
            check(f.done && !f.completed && folder.message == couldNot && loginRuns().isEmpty && opened.isEmpty && authBytes() == folderBytes,
                  "permission denied on ~/.grok: Couldn't check, no sign-in, auth.json unchanged")

            // Timeouts: the saved login is readable, Grok's helper never answers.
            try helperMode("authhang"); resetLogin(); opened = []
            let tb = authBytes(), ts = authStamp(), started = Date()
            let slow = makeSetup(); let t = signIn(slow, seconds: 30)
            check(t.done && !t.completed && slow.message == couldNot && Date().timeIntervalSince(started) >= 9, "helper's sign-in step times out (10 s): Couldn't check (got \(slow.message))")
            check(untouched(tb, ts), "sign-in step timeout: no sign-in, auth.json byte-identical")
            try helperMode("hangversion")
            check(run { await config.signInCheck() } == .couldNotCheck, "helper's start times out: couldNotCheck")
            let hung = makeSetup(); let h = signIn(hung)
            check(h.done && !h.completed && hung.message == couldNot && untouched(tb, ts), "start timeout: Couldn't check, no sign-in, auth.json byte-identical")

            // A saved login Grok accepts: used as it is.
            try helperMode("good"); resetLogin()
            let ok = makeSetup(); let o = signIn(ok)
            check(o.done && o.completed && !ok.grokChoice && untouched(tb, ts), "saved login Grok accepts: confirmed, no warning, nothing changed")

            // A saved login Grok refuses (expired): the warning, and Cancel keeps it.
            try helperMode("authfail"); resetLogin(); opened = []
            var done = false
            let warn = makeSetup(); warn.signIn("grok") { done = true }
            check(wait { warn.grokChoice }, "saved login Grok refuses: the warning appears")
            check(warn.message == warning && warn.agent == "grok" && untouched(tb, ts), "the warning says it signs you out everywhere; nothing has changed yet")
            warn.cancel(); spin(5)
            check(warn.agent == nil && !warn.grokChoice && !done && warn.message == kept, "Cancel at the warning: \"\(kept)\" (got \(warn.message))")
            check(untouched(tb, ts), "Cancel at the warning: no sign-in, auth.json byte-identical")
            // Continue: only now does Grok's login run.
            warn.signIn("grok") { done = true }
            check(wait { warn.grokChoice } && loginRuns().isEmpty, "the warning again, still nothing run")
            warn.continueGrokSignIn()
            check(wait(20) { warn.agent == nil } && done && loginRuns() == ["--no-auto-update login --oauth"] && helperSignedIn(), "Continue: Grok's login runs and the new sign-in is confirmed")
            // Continue, then cancel once the login has started: now they are signed out, and told so.
            try helperMode("authfail"); try saveLogin(); try loginMode("hang"); resetLogin(); opened = []
            let late = makeSetup(); late.signIn("grok") {}
            check(wait { late.grokChoice }, "warning before the late cancel")
            late.continueGrokSignIn()
            check(wait { loginPID() != nil && !opened.isEmpty }, "after Continue the login starts")
            late.cancel()
            check(late.message == signedOut && wait(5) { authBytes() == Data("{}".utf8) }, "cancel after the login started: \"\(signedOut)\"")
            if let pid = loginPID() { check(wait(5) { !alive(pid) }, "late cancel: the login process is gone") }
        }

        print("== 6. The same rules from setup (\"Connect your accounts\", its model)")
        do {
            let root = base.appendingPathComponent("rules-setup/Library"); try files.createDirectory(at: root, withIntermediateDirectories: true)
            AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
            SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
            UserIdentity.invalidate(); SetupModel.shared.reload()
            let env = WorkspaceEnvironment(staging: true, library: root)
            let store = ConversationStore(directory: root, transportFactory: { agent, _ in
                agent == "grok" ? NativeGrokTransport(configuration: config) as NativeAgentTransport : CountingTeammate(agent)
            }, environment: env, workspaceSandbox: env, sqlite: false)
            defer { store.shutdown() }
            let harness = SetupStepHarness(store: store, connector: NativeSetupSignIn(make: { makeSetup() }), installed: { $0 == "grok" })
            harness.picked = ["grok"]
            check(harness.status("grok") == .notChecked, "accounts step, Grok installed and not checked")
            func grokStatus() -> SetupAccountStatus? { harness.status("grok") }
            func signingIn() -> Bool { if case .signingIn = grokStatus() { return true }; return false }

            try helperMode("authfail"); try saveLogin(); try loginMode("ok"); resetLogin(); opened = []
            let b1 = authBytes(); chmod(authFile.path, 0o000); let s1 = authStamp()
            harness.signIn("grok")
            check(signingIn() && wait { grokStatus() == .failed(couldNot) }, "setup, permission denied: Couldn't check (got \(String(describing: grokStatus())))")
            check(harness.card("grok") == couldNot, "setup, permission denied: the card says \"\(couldNot)\"")
            let s1after = authStamp(); chmod(authFile.path, 0o600)
            check(loginRuns().isEmpty && opened.isEmpty && s1after == s1 && authBytes() == b1, "setup, permission denied: no sign-in, auth.json byte-identical")

            try helperMode("hangversion"); resetLogin(); opened = []
            let b2 = authBytes(), s2 = authStamp()
            harness.signIn("grok")
            check(signingIn() && wait(20) { grokStatus() == .failed(couldNot) } && untouched(b2, s2), "setup, the check times out: Couldn't check, no sign-in, auth.json byte-identical")

            try helperMode("authfail"); resetLogin(); opened = []
            harness.signIn("grok")
            check(wait { grokStatus() == .replaceWarning(warning) }, "setup, existing login: the warning appears (got \(String(describing: grokStatus())))")
            check(harness.source.state(.grok) == .waitingOnYou(warning) && harness.card("grok") == warning && untouched(b2, s2), "setup, existing login: the card shows the warning; nothing changed yet")
            harness.source.cancel(.grok); spin(5)
            check(!store.isTeammateAdded("grok") && grokStatus() == .cancelled && harness.card("grok") == kept, "setup, Cancel at the warning: \"\(kept)\" (got \(harness.card("grok")))")
            check(untouched(b2, s2), "setup, Cancel at the warning: no sign-in, auth.json byte-identical")

            try loginMode("hang"); resetLogin(); opened = []
            harness.signIn("grok")
            check(wait { grokStatus() == .replaceWarning(warning) }, "setup: the warning again")
            harness.source.continueChoice(.grok)
            check(wait { loginPID() != nil && !opened.isEmpty && signingIn() }, "setup, Continue: Grok's login starts")
            harness.source.cancel(.grok); spin(5)
            check(grokStatus() == .cancelled && harness.card("grok") == signedOut, "setup, cancel after the login started: \"\(signedOut)\"")
            if let pid = loginPID() { check(wait(5) { !alive(pid) }, "setup: the login process is gone") }
        }

        print("== 7. The same rules from Settings › Teammates (Add teammate › Grok card, and Grok's page)")
        do {
            let root = base.appendingPathComponent("rules-teammates/Library"); try files.createDirectory(at: root, withIntermediateDirectories: true)
            AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
            GrokSeat.activate(GrokTeammatePreferences())
            let env = WorkspaceEnvironment(staging: true, library: root)
            let store = ConversationStore(directory: root, transportFactory: { agent, _ in
                agent == "grok" ? NativeGrokTransport(configuration: config) as NativeAgentTransport : CountingTeammate(agent)
            }, environment: env, workspaceSandbox: env, sqlite: false)
            defer { store.shutdown() }
            check(store.createGrokTeammate(name: "Grok"), "Grok teammate created")
            // SwiftUI builds no accessibility tree without an assistive client, so the buttons are
            // pressed the way setup's tests press theirs: each surface, once drawn, registers the
            // buttons it shows now and the very actions they run (GrokSignInControls).
            func surface(_ name: String, _ make: (NativeProviderSetup) -> AnyView) {
                let setup = makeSetup()
                let window = NSWindow(contentRect: offscreenRect(width: 760, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.orderBack(nil)
                let host = NSHostingView(rootView: make(setup))
                host.frame = NSRect(x: 0, y: 0, width: 760, height: 900); window.contentView = host
                defer { window.contentView = nil; window.orderOut(nil); setup.cancel(); GrokSignInControls.testSurfaces[name] = nil }
                spin(4)
                check(GrokSignInControls.testSurfaces[name] != nil, "\(name): drawn, with its Grok sign-in buttons")
                /// Presses a button the surface shows now; false if it doesn't show it.
                func pressed(_ title: String) -> Bool {
                    wait(5) {
                        host.layoutSubtreeIfNeeded()
                        guard let control = GrokSignInControl(rawValue: title), let action = GrokSignInControls.testSurfaces[name]?()[control] else { return false }
                        action(); return true
                    }
                }
                func showing() -> Set<String> { Set((GrokSignInControls.testSurfaces[name]?() ?? [:]).keys.map(\.rawValue)) }

                try? helperMode("authfail"); try? saveLogin(); try? loginMode("ok"); resetLogin(); opened = []
                let b1 = authBytes(); chmod(authFile.path, 0o000); let s1 = authStamp()
                check(pressed("Sign in with Grok…"), "\(name): Sign in with Grok… is there and pressed")
                check(wait(15) { setup.agent == nil && setup.message == couldNot }, "\(name), permission denied: \"\(couldNot)\" (got \(setup.message))")
                let s1after = authStamp(); chmod(authFile.path, 0o600)
                check(loginRuns().isEmpty && opened.isEmpty && s1after == s1 && authBytes() == b1, "\(name), permission denied: no sign-in, auth.json byte-identical")

                try? helperMode("hangversion"); resetLogin(); opened = []
                let b2 = authBytes(), s2 = authStamp()
                check(pressed("Sign in with Grok…") && wait(20) { setup.agent == nil && setup.message == couldNot } && untouched(b2, s2), "\(name), the check times out: Couldn't check, nothing changed")

                try? helperMode("authfail"); resetLogin(); opened = []
                check(pressed("Sign in with Grok…") && wait { setup.grokChoice && setup.message == warning }, "\(name), existing login: the warning appears")
                check(wait(5) { showing() == ["Cancel", "Continue"] }, "\(name): the warning shows exactly Cancel and Continue (got \(showing()))")
                check(pressed("Cancel"), "\(name): the warning's Cancel is there and pressed")
                check(wait(5) { setup.agent == nil && setup.message == kept } && untouched(b2, s2), "\(name), Cancel at the warning: \"\(kept)\", auth.json byte-identical")

                try? loginMode("hang"); resetLogin(); opened = []
                check(pressed("Sign in with Grok…") && wait { setup.grokChoice }, "\(name): the warning again")
                check(pressed("Continue") && wait { loginPID() != nil && !opened.isEmpty }, "\(name), Continue: Grok's login starts")
                check(wait(5) { showing() == ["Cancel sign-in"] }, "\(name): while the login runs, only Cancel sign-in (got \(showing()))")
                check(pressed("Cancel sign-in") && wait(5) { setup.agent == nil && setup.message == signedOut }, "\(name), cancel after the login started: \"\(signedOut)\" (got \(setup.message))")
                if let pid = loginPID() { check(wait(5) { !alive(pid) }, "\(name): the login process is gone") }
            }
            let installer = ConnectorInstaller(refusal: { nil })
            surface("Add teammate › Grok") { AnyView(GrokConnectionCard(store: store, signIn: $0, installer: installer).frame(width: 560).padding(20)) }
            surface("Teammates › Grok page") { setup in AnyView(ScrollView { TeammatePage(store: store, agent: "grok", setup: setup, installer: installer, selected: .constant("grok")) }) }
        }

        // Jason's own Grok sign-in file is never opened by these tests; its metadata (not its bytes) is compared.
        check(realStamp() == realBefore, "the Mac's real ~/.grok/auth.json: same inode, size and modification time as before the run")
        print(failures == 0 ? "PASS: \(checks) Grok sign-in checks" : "FAILED: \(failures) of \(checks)")
        if failures > 0 { exit(1) }
    }
}
