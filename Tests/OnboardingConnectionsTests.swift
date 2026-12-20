import Foundation
import Darwin

/// Connecting Claude/Codex accounts from first-run setup.
/// Fake connectors and the real NativeProviderSetup driven against a mock official
/// tool in a temporary folder. No real credentials, accounts, browser or library.
@MainActor final class FakeConnector: SetupSignInConnector {
    var starts: [String] = [], cancels = 0
    var refuse: String?
    var progress: ((String) -> Void)?, ended: ((SetupSignInEnd) -> Void)?
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) {
        if let refuse { return (false, refuse) }
        starts.append(provider); self.progress = progress; self.ended = ended
        return (true, "")
    }
    func cancel() { cancels += 1 }
}

@main struct OnboardingConnectionsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("silkwire-onboarding-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        var clock = Date(timeIntervalSince1970: 1_000_000)
        func tick() -> Date { clock = clock.addingTimeInterval(1); return clock }
        /// A reading as the connector reports it: an explicit official status unless
        /// `legacy` (an old payload with only the Boolean).
        func detail(_ agent: String, signedIn: Bool, installed: Bool = true, at: Date, status: ConnectorStatus? = nil, legacy: Bool = false) -> ConnectionDetail {
            ConnectionDetail(agent: agent, installed: installed, signedIn: signedIn, account: "fixture", model: "fixture", effort: "fixture", speed: "fixture", permissions: "fixture", usage: [], models: [], note: nil, checkedAt: at,
                             accountStatus: legacy ? nil : status ?? (signedIn ? .confirmed : .signedOut))
        }

        // MARK: Picking a teammate or opening sign-in is not "connected"
        do {
            var refreshes = 0
            let fake = FakeConnector()
            let accounts = SetupAccounts(connector: fake, installed: { _ in true }, refresh: { refreshes += 1; return true }, now: tick)
            let state = SetupState(teammates: ["claude", "codex", "eve"])
            let encoded = String(decoding: try JSONEncoder().encode(state), as: UTF8.self).lowercased()
            check(!encoded.contains("signed") && !encoded.contains("connect"), "setup progress has no sign-in field to save, so picking teammates can't mark anyone connected")
            for agent in ["claude", "codex"] {
                check(accounts.status(agent, details: [], loading: false) == .notChecked, "\(agent): picked but unchecked shows Not checked yet, not Signed in")
                check(accounts.status(agent, details: [], loading: true) == .checking, "\(agent): while Silkwire reads existing sign-ins it shows Checking")
                check(accounts.status(agent, details: [detail(agent, signedIn: false, at: tick())], loading: false) == .signedOut, "\(agent): a check that found no account shows Not signed in")
                check(accounts.status(agent, details: [detail(agent, signedIn: true, at: tick())], loading: false) == .signedIn, "\(agent): an existing confirmed account shows Signed in")
                let absent = SetupAccounts(connector: fake, installed: { _ in false }, refresh: { true }, now: tick)
                check(absent.status(agent, details: [detail(agent, signedIn: false, installed: false, at: tick())], loading: false) == .notInstalled, "\(agent): a check that found no official app shows Not installed")
                check(accounts.status(agent, details: [detail(agent, signedIn: false, installed: false, at: tick())], loading: false) == .notChecked, "\(agent): a 'missing' reading taken before the app was installed gives way to discovery finding it")
            }
            accounts.signIn("claude", details: [], loading: false)
            check(fake.starts == ["claude"], "Sign in opens the official sign-in once")
            check(accounts.status("claude", details: [], loading: false) == .signingIn("Starting the official sign-in…"), "opening sign-in shows Signing in")
            check(!accounts.status("claude", details: [], loading: false).isConnected, "opening sign-in does not count as connected")
            fake.progress?("Finish signing in in your browser.")
            check(accounts.status("claude", details: [], loading: false) == .signingIn("Finish signing in in your browser."), "the official tool's own progress text is shown")
            check(!accounts.status("claude", details: [detail("claude", signedIn: true, at: tick())], loading: false).isConnected, "a pending sign-in shows Signing in even next to an older reading")
            check(refreshes == 0, "nothing re-checks the store before the tool confirms")
            accounts.signIn("eve", details: [], loading: false)
            check(fake.starts == ["claude"], "OpenClaw never goes through provider sign-in")
        }

        // MARK: Success
        do {
            var refreshes = 0
            let fake = FakeConnector()
            let accounts = SetupAccounts(connector: fake, installed: { _ in true }, refresh: { refreshes += 1; return true }, now: tick)
            accounts.signIn("codex", details: [], loading: false)
            fake.ended?(.confirmed)
            check(accounts.status("codex", details: [], loading: false) == .signedIn && accounts.running == nil, "success: confirmed by the official tool shows Signed in")
            check(refreshes == 1, "success: Connections' account check runs once afterwards")
            check(accounts.status("codex", details: [], loading: true) == .signedIn, "success: stays Signed in while the follow-up check runs")
            check(accounts.status("codex", details: [detail("codex", signedIn: false, at: tick())], loading: true) == .signedIn, "success: a partial reading from the unfinished follow-up check doesn't override yet")
            accounts.checkFinished()
            check(accounts.status("codex", details: [detail("codex", signedIn: true, at: tick())], loading: false) == .signedIn, "success: the follow-up check agrees")
            check(accounts.status("codex", details: [detail("codex", signedIn: false, at: tick())], loading: false) == .signedOut, "success: a newer completed check that finds an explicit sign-out wins")
            let other = accounts.status("claude", details: [], loading: false)
            check(other == .checkUnavailable && !other.isConnected, "success for one provider says nothing about the other; its missing result is 'couldn't check'")
        }

        // MARK: An older check still in flight can't undo a confirmed sign-in
        do {
            var refreshes = 0, checkRunning = false
            let fake = FakeConnector()
            let accounts = SetupAccounts(connector: fake, installed: { _ in true }, refresh: { guard !checkRunning else { return false }; refreshes += 1; checkRunning = true; return true }, now: tick)
            check(accounts.status("claude", details: [], loading: true) == .checking && !SetupAccountStatus.checking.canSignIn, "while a check runs, setup shows Checking and doesn't offer sign-in")
            accounts.signIn("claude", details: [], loading: true)
            check(fake.starts.isEmpty, "sign-in isn't started while a check runs")
            // Sign-in starts; then a check this model didn't start (say the idle usage refresh) begins.
            accounts.signIn("claude", details: [], loading: false)
            checkRunning = true
            fake.ended?(.confirmed)
            check(refreshes == 0 && accounts.checkPending, "race: the follow-up check waits for the running one")
            let stale = detail("claude", signedIn: false, at: tick())
            check(accounts.status("claude", details: [stale], loading: false) == .signedIn, "race: the older check's late 'not signed in' doesn't undo the confirmation")
            checkRunning = false; accounts.checkFinished()
            check(refreshes == 1 && !accounts.checkPending, "race: a fresh check starts once the old one ends")
            check(accounts.status("claude", details: [stale], loading: false) == .signedIn, "race: the foreign check finishing doesn't let its reading through")
            check(accounts.status("claude", details: [], loading: true) == .signedIn, "race: still Signed in while the fresh check runs")
            accounts.checkFinished()
            check(accounts.status("claude", details: [detail("claude", signedIn: true, at: tick())], loading: false) == .signedIn, "race: the fresh check's reading is used")
            check(refreshes == 1, "race: no extra checks once caught up")
        }

        // MARK: Check ordering: an older check can't override a later sign-in; a newer completed one can
        do {
            var refreshes = 0, checkRunning = false
            let fake = FakeConnector()
            let accounts = SetupAccounts(connector: fake, installed: { _ in true }, refresh: { guard !checkRunning else { return false }; refreshes += 1; checkRunning = true; return true }, now: tick)
            accounts.checkAgain(loading: false)                       // check A starts (before the sign-in)
            check(refreshes == 1 && accounts.checkInFlight != nil, "order: check A started by this model")
            accounts.signIn("codex", details: [], loading: false)    // sign-in starts while A runs
            fake.ended?(.confirmed)                                   // and is confirmed before A ends
            check(accounts.checkPending, "order: the follow-up check waits for A")
            let fromA = detail("codex", signedIn: false, at: tick()) // A's reading lands after the confirmation
            checkRunning = false; accounts.checkFinished()            // A ends; follow-up check B starts
            check(accounts.status("codex", details: [fromA], loading: false) == .signedIn, "order: check A started before the sign-in can't override it, though its reading landed later")
            check(refreshes == 2 && accounts.checkInFlight != nil, "order: check B starts after A ends")
            check(accounts.status("codex", details: [detail("codex", signedIn: false, at: tick())], loading: true) == .signedIn, "order: check B can't override until it has finished")
            checkRunning = false; accounts.checkFinished()            // B ends
            check(accounts.status("codex", details: [detail("codex", signedIn: false, at: tick())], loading: false) == .signedOut, "order: check B, newer and finished, can override with an explicit sign-out")
            check(accounts.status("codex", details: [detail("codex", signedIn: true, at: tick())], loading: false) == .signedIn, "order: check B confirming the account shows Signed in")
        }
        do {
            // Exploratory hardening, not a reproduced live-app bug (Eve review 253B2C45):
            // with a constant clock, timestamps can't order events; event order still does.
            let fixed = Date(timeIntervalSince1970: 5_000)
            let fake = FakeConnector()
            let accounts = SetupAccounts(connector: fake, installed: { _ in true }, refresh: { true }, now: { fixed })
            accounts.checkAgain(loading: false); accounts.checkFinished()
            accounts.signIn("claude", details: [], loading: false); fake.ended?(.confirmed)
            let sameTime = detail("claude", signedIn: false, at: fixed)
            check(accounts.status("claude", details: [sameTime], loading: false) == .signedIn, "exploratory hardening: an equal-timestamp older reading can't undo a confirmed sign-in")
            accounts.checkFinished()
            check(accounts.status("claude", details: [sameTime], loading: false) == .signedOut, "exploratory hardening: a later finished check wins even with an equal timestamp")
        }

        // MARK: Timeouts and missing results stay "couldn't check", never "signed out"
        do {
            var checkRunning = false
            let fake = FakeConnector()
            let accounts = SetupAccounts(connector: fake, installed: { _ in true }, refresh: { guard !checkRunning else { return false }; checkRunning = true; return true }, now: tick)
            check(accounts.status("claude", details: [], loading: false) == .notChecked, "missing: before any check, Not checked yet")
            accounts.checkAgain(loading: false); checkRunning = false; accounts.checkFinished()
            let missing = accounts.status("claude", details: [], loading: false)
            check(missing == .checkUnavailable && !missing.isConnected && missing != .signedOut, "timeout: a finished check with no result is 'couldn't check', not signed out")
            check(SetupAccountCopy.line(missing, provider: "claude").contains("doesn't mean you're signed out") && missing.canSignIn, "timeout: copy says it isn't a sign-out, and offers sign-in")
            let legacy = accounts.status("claude", details: [detail("claude", signedIn: false, at: tick(), legacy: true)], loading: false)
            check(legacy == .checkUnavailable, "missing: an old payload with only signedIn=false is 'couldn't check', not signed out")
            check(accounts.status("claude", details: [detail("claude", signedIn: false, at: tick(), status: .unavailable)], loading: false) == .checkUnavailable, "unavailable: a failed or unknown connector response is 'couldn't check'")
            // A confirmed sign-in, then the follow-up check times out with no reading.
            accounts.signIn("codex", details: [], loading: false); fake.ended?(.confirmed)
            checkRunning = false; accounts.checkFinished()
            check(accounts.status("codex", details: [], loading: false) == .signedIn, "timeout: a follow-up check with no result doesn't undo a confirmation")
        }

        // MARK: The connector's states, each shown separately
        do {
            let expected: [ConnectorStatus: SetupAccountStatus] = [.missing: .notInstalled, .notChecked: .notChecked, .signedOut: .signedOut, .confirmed: .signedIn, .unavailable: .checkUnavailable, .unsupportedAccount: .unsupportedAccount]
            check(ConnectorStatus.allCases.allSatisfy { SetupAccountStatus($0) == expected[$0] }, "every connector state maps to its own setup state")
            check(Set(ConnectorStatus.allCases.map { SetupAccountCopy.line(SetupAccountStatus($0), provider: "codex") }).count == ConnectorStatus.allCases.count, "every connector state has its own wording")
            let accounts = SetupAccounts(connector: FakeConnector(), installed: { _ in false }, refresh: { true }, now: tick)
            for status in ConnectorStatus.allCases {
                let installed = status != .missing
                let reading = detail("codex", signedIn: status == .confirmed, installed: installed, at: tick(), status: status)
                check(accounts.status("codex", details: [reading], loading: false) == expected[status], "reading '\(status.rawValue)' shows \(expected[status]!)")
            }
            check(SetupAccountStatus.unsupportedAccount.canSignIn && SetupAccountCopy.line(.unsupportedAccount, provider: "codex").contains("never API keys"), "unsupported account: explains no API keys and offers ChatGPT sign-in")
            check(!SetupAccountStatus.checkUnavailable.isConnected && !SetupAccountStatus.notChecked.isConnected && !SetupAccountStatus.unsupportedAccount.isConnected, "only a confirmed account counts as signed in")
            let installedNow = SetupAccounts.officialToolInstalled("codex")
            check(installedNow == (ProviderPaths.discover(.codex).executable != nil), "the installed check uses the shared ProviderPaths resolver")
        }

        // MARK: Cancel
        do {
            var refreshes = 0
            let fake = FakeConnector()
            let accounts = SetupAccounts(connector: fake, installed: { _ in true }, refresh: { refreshes += 1; return true }, now: tick)
            accounts.signIn("claude", details: [], loading: false)
            let staleEnded = fake.ended, staleProgress = fake.progress
            accounts.cancel()
            check(fake.cancels == 1 && accounts.running == nil, "cancel: the official sign-in is cancelled")
            check(accounts.status("claude", details: [], loading: false) == .cancelled, "cancel: shows Sign-in cancelled")
            staleProgress?("late progress"); staleEnded?(.confirmed)
            check(accounts.status("claude", details: [], loading: false) == .cancelled && refreshes == 0, "cancel: a late confirmation from the cancelled attempt is ignored")
            check(SetupAccountCopy.button(.cancelled, provider: "claude") == "Sign in to Claude" && SetupAccountStatus.cancelled.canSignIn, "cancel: offers the same 'Sign in to Claude' again (onboarding polish: one action, same words)")
            accounts.signIn("claude", details: [], loading: false)
            check(fake.starts == ["claude", "claude"], "cancel: retry starts a fresh attempt")
            fake.ended?(.confirmed)
            check(accounts.status("claude", details: [], loading: false) == .signedIn && refreshes == 1, "cancel: the retry can succeed")
            accounts.cancel()
            check(fake.cancels == 1, "cancel with nothing pending does nothing")
        }

        // MARK: Failure and retry
        do {
            var refreshes = 0
            let fake = FakeConnector()
            let accounts = SetupAccounts(connector: fake, installed: { _ in true }, refresh: { refreshes += 1; return true }, now: tick)
            accounts.signIn("codex", details: [], loading: false)
            fake.ended?(.notConfirmed("ChatGPT sign-in was not confirmed. Try again, or complete sign-in using the official Codex app/CLI, then Check again."))
            let failed = accounts.status("codex", details: [], loading: false)
            check(failed == .failed("ChatGPT sign-in was not confirmed. Try again, or complete sign-in using the official Codex app/CLI, then Check again."), "failure: the tool's sanitized reason is shown")
            check(!failed.isConnected && failed.canSignIn && SetupAccountCopy.button(failed, provider: "codex") == "Sign in to Codex" && refreshes == 0, "failure: not connected, offers 'Sign in to Codex' again, no check")
            check(accounts.status("codex", details: [detail("codex", signedIn: false, at: clock.addingTimeInterval(-10))], loading: false) == failed, "failure: an older reading doesn't hide the failure")
            accounts.signIn("codex", details: [], loading: false)
            fake.ended?(.notConfirmed(""))
            check(accounts.status("codex", details: [], loading: false) == .failed(SetupAccounts.notConfirmed("codex")), "failure: an empty reason gets plain words")
            accounts.signIn("codex", details: [], loading: false)
            fake.ended?(.confirmed)
            check(accounts.status("codex", details: [], loading: false) == .signedIn && fake.starts.count == 3, "failure: retry can succeed")
            // A sign-in finished elsewhere (official CLI), then Check again.
            accounts.signIn("claude", details: [], loading: false)
            fake.ended?(.notConfirmed("Claude sign-in was not confirmed."))
            accounts.checkAgain(loading: false)
            check(refreshes == 2, "Check again re-reads existing sign-ins")
            check(accounts.status("claude", details: [detail("claude", signedIn: true, at: tick())], loading: true) == .failed("Claude sign-in was not confirmed."), "the failure stays until Check again has finished")
            accounts.checkFinished()
            check(accounts.status("claude", details: [detail("claude", signedIn: true, at: tick())], loading: false) == .signedIn, "a newer completed reading replaces an older failure")
        }

        // MARK: One at a time; Check again is fenced
        do {
            var refreshes = 0
            let fake = FakeConnector()
            let accounts = SetupAccounts(connector: fake, installed: { _ in true }, refresh: { refreshes += 1; return true }, now: tick)
            accounts.signIn("claude", details: [], loading: false)
            accounts.signIn("codex", details: [], loading: false)
            check(fake.starts == ["claude"] && accounts.running == "claude", "only one sign-in runs at a time")
            accounts.checkAgain(loading: false)
            check(refreshes == 0, "Check again waits while a sign-in is pending")
            accounts.cancel(); accounts.checkAgain(loading: true)
            check(refreshes == 0, "Check again doesn't stack on a running check")
            accounts.signIn("codex", details: [detail("codex", signedIn: true, at: tick())], loading: false)
            check(fake.starts == ["claude"], "an already signed-in account isn't signed in again")
        }

        // MARK: Unavailable connector
        do {
            var refreshes = 0
            let fake = FakeConnector(); fake.refuse = "Private agent tests cannot inspect or change provider sign-ins."
            let accounts = SetupAccounts(connector: fake, installed: { _ in true }, refresh: { refreshes += 1; return true }, now: tick)
            accounts.signIn("claude", details: [], loading: false)
            let status = accounts.status("claude", details: [], loading: false)
            check(status == .signInUnavailable("Private agent tests cannot inspect or change provider sign-ins."), "unavailable: the connector's refusal is shown")
            check(!status.isConnected && accounts.running == nil && refreshes == 0 && SetupAccountCopy.button(status, provider: "claude") == "Sign in to Claude", "unavailable: not connected, nothing pending, 'Sign in to Claude' offered again")
            accounts.signIn("claude", details: [], loading: false)
            check(fake.starts.isEmpty && accounts.status("claude", details: [], loading: false) == status, "unavailable: retry asks the connector again and stays truthful")
            fake.refuse = ""
            accounts.signIn("codex", details: [], loading: false)
            check(accounts.status("codex", details: [], loading: false) == .signInUnavailable("Sign-in isn't available here. You can sign in later from Teammates."), "unavailable: a silent refusal still gets plain words (Teammates, as the sidebar calls it)")

            let missing = FakeConnector()
            let noTools = SetupAccounts(connector: missing, installed: { _ in false }, refresh: { true }, now: tick)
            check(noTools.status("codex", details: [], loading: false) == .notInstalled, "not installed: missing official app shown before any check")
            noTools.signIn("codex", details: [], loading: false)
            check(missing.starts.isEmpty, "not installed: sign-in isn't started")
            check(SetupAccountCopy.line(.notInstalled, provider: "codex").contains("Install Codex") && !SetupAccountCopy.line(.notInstalled, provider: "codex").contains("doesn't install"), "not installed: copy points to the Install Codex button and no longer contradicts it")
        }

        // MARK: Copy: requirements without promising every plan works
        for provider in ["claude", "codex"] {
            let text = SetupAccountCopy.requirement(provider).lowercased()
            check(text.contains(provider == "codex" ? "up to openai" : "up to anthropic") && text.contains("confirms the account only") && !text.contains("won't be confirmed"), "\(provider): copy says sign-in confirms the account only and the provider decides the plan")
            let signedIn = SetupAccountCopy.line(.signedIn, provider: provider)
            check(signedIn.contains("doesn't show whether your plan includes"), "\(provider): Signed in never promises the plan works")
            let cancelled = SetupAccountCopy.line(.cancelled, provider: provider)
            check(!cancelled.contains("Nothing was changed") && cancelled.contains("stopped waiting") && cancelled.contains("may still be signed in") && cancelled.contains("doesn't sign you out"), "\(provider): cancel says Silkwire stopped waiting; a finished sign-in may remain; no sign-out")
            check(!text.contains("every plan") && !text.contains("all plans") && !text.contains("any plan") && text.contains("api keys"), "\(provider): copy promises no plan and mentions no API keys")
        }
        check(SetupAccountCopy.openClaw.contains("set up separately") && SetupAccountCopy.openClaw.contains("Teammates"), "OpenClaw copy keeps its separate setup clear (and points to Teammates)")

        // MARK: Real NativeProviderSetup through the adapter, against a mock official tool
        let mock = base.appendingPathComponent("provider.py")
        try #"""
#!/usr/bin/python3
import json,os,sys,time
mode=open('mode').read()
def emit(v):
 print(json.dumps(v),flush=True)
def record(v):
 with open('methods','a') as f: f.write(v+'\n')
if len(sys.argv)>1 and sys.argv[1]=='auth':
 record(' '.join(sys.argv[1:]))
 if sys.argv[2]=='status':
  signed=mode=='existing' or os.path.exists('signed')
  emit({'loggedIn':signed,'authMethod':'claude.ai'})
  sys.exit(0)
 if mode=='slow': time.sleep(30)
 if mode=='failed':
  print('private-diagnostic https://example.invalid/token=private')
  sys.exit(1)
 open('signed','w').write('yes')
 sys.exit(0)
for line in sys.stdin:
 event=json.loads(line); method=event.get('method'); record(method)
 if 'id' not in event: continue
 result={}
 if method=='account/read':
  signed=mode=='existing' or os.path.exists('signed')
  result={'account':{'type':'chatgpt'} if signed else None}
 if method=='account/login/start':
  result={'type':'chatgpt','authUrl':'https://auth.openai.com/oauth/authorize?state=synthetic','loginId':'synthetic-id'}
 emit({'id':event['id'],'result':result})
 if method=='account/login/start' and mode not in ['slow']:
  if mode!='failed': open('signed','w').write('yes')
  emit({'method':'account/login/completed','params':{'loginId':'synthetic-id','success':mode!='failed','error':'private-diagnostic'}})
"""#.write(to: mock, atomically: true, encoding: .utf8)
        chmod(mock.path, 0o700)
        func folder(_ mode: String) throws -> URL {
            let root = base.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try mode.write(to: root.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            return root
        }
        func methods(_ root: URL) -> String { (try? String(contentsOf: root.appendingPathComponent("methods"), encoding: .utf8)) ?? "" }
        func settle(_ predicate: () -> Bool) async -> Bool {
            for _ in 0..<600 { if predicate() { return true }; try? await Task.sleep(nanoseconds: 10_000_000) }
            return false
        }
        func real(_ mode: String, claude: String? = nil, timeout: Double = 2) throws -> (SetupAccounts, NativeProviderSetup, URL, () -> Int, () -> Int) {
            let root = try folder(mode)
            var browser = 0, refreshes = 0
            let native = NativeProviderSetup(codex: mock.path, claude: claude ?? mock.path, directory: root, loginTimeout: timeout, openBrowser: { _ in browser += 1; return true })
            let accounts = SetupAccounts(connector: NativeSetupSignIn(native), installed: { _ in true }, refresh: { refreshes += 1; return true })
            return (accounts, native, root, { browser }, { refreshes })
        }
        for provider in ["codex", "claude"] {
            let (accounts, _, root, browser, refreshes) = try real("good")
            accounts.signIn(provider, details: [], loading: false)
            check(accounts.status(provider, details: [], loading: false).isBusy, "real \(provider): shows Signing in while the official tool runs")
            let done = await settle { accounts.running == nil }
            check(done && accounts.status(provider, details: [], loading: false) == .signedIn, "real \(provider): success confirmed by the official tool")
            check(refreshes() == 1 && (provider == "claude" || browser() == 1), "real \(provider): browser opened by the tool, then one account check")
            let log = methods(root)
            check(!log.contains("turn/") && !log.contains("thread/") && !log.contains("logout"), "real \(provider): sign-in sends no chat and resets nothing")
        }
        do {
            let (accounts, _, root, browser, _) = try real("existing")
            accounts.signIn("claude", details: [], loading: false)
            let done = await settle { accounts.running == nil }
            check(done && accounts.status("claude", details: [], loading: false) == .signedIn && browser() == 0 && !methods(root).contains("auth login"), "real: an existing Claude sign-in is reused without a browser")
        }
        for provider in ["codex", "claude"] {
            let (accounts, _, _, _, refreshes) = try real("failed", timeout: 1)
            accounts.signIn(provider, details: [], loading: false)
            let done = await settle { accounts.running == nil }
            let status = accounts.status(provider, details: [], loading: false)
            let text = SetupAccountCopy.line(status, provider: provider)
            check(done && !status.isConnected && status.isRetry && refreshes() == 0, "real \(provider): failure is shown, not connected, Try again offered")
            check(!text.contains("private-diagnostic") && !text.contains("https:"), "real \(provider): no private tool output reaches setup")
        }
        do {
            let (accounts, _, _, _, _) = try real("good", claude: base.appendingPathComponent("missing-claude").path, timeout: 1)
            accounts.signIn("claude", details: [], loading: false)
            let done = await settle { accounts.running == nil }
            check(done && accounts.status("claude", details: [], loading: false).isRetry, "real: a missing official tool fails truthfully")
        }
        for provider in ["codex", "claude"] {
            let (accounts, native, root, _, refreshes) = try real("slow", timeout: 30)
            accounts.signIn(provider, details: [], loading: false)
            let reached = await settle { methods(root).contains(provider == "codex" ? "account/login/start" : "auth login") }
            accounts.cancel()
            try? await Task.sleep(nanoseconds: 300_000_000)
            check(reached && native.agent == nil && accounts.status(provider, details: [], loading: false) == .cancelled && refreshes() == 0, "real \(provider): cancel stops the official sign-in and stays cancelled")
            if provider == "codex" { check(await settle { methods(root).contains("account/login/cancel") }, "real codex: the pending browser login is cancelled with the tool") }
        }
        do {
            // Two setups sharing one sign-in tool: the second can't start while the first runs.
            let root = try folder("slow")
            let native = NativeProviderSetup(codex: mock.path, claude: mock.path, directory: root, loginTimeout: 30, openBrowser: { _ in true })
            let first = SetupAccounts(connector: NativeSetupSignIn(native), installed: { _ in true }, refresh: { true })
            let second = SetupAccounts(connector: NativeSetupSignIn(native), installed: { _ in true }, refresh: { true })
            first.signIn("codex", details: [], loading: false)
            second.signIn("claude", details: [], loading: false)
            check(second.status("claude", details: [], loading: false) == .signInUnavailable("Another sign-in is still running. Finish or cancel it, then try again.") && second.running == nil && first.running == "codex", "real: a busy sign-in tool is reported unavailable, not pending, and the first keeps going")
            first.cancel()
        }
        for provider in ["codex", "claude"] {
            // The official tool never answers: the sign-in times out.
            let (accounts, _, _, _, refreshes) = try real("slow", timeout: 0.4)
            accounts.signIn(provider, details: [], loading: false)
            let done = await settle { accounts.running == nil }
            let status = accounts.status(provider, details: [], loading: false)
            check(done && status.isRetry && status != .signedOut && !status.isConnected && refreshes() == 0, "real \(provider): a timed-out sign-in is 'not confirmed' with Try again, never signed out")
        }
        NativeProcess.shutdownOwnedGroups()

        // MARK: Resumed setup and returning from sign-in
        let setupFolder = base.appendingPathComponent("Setup", isDirectory: true)
        let aboutFolder = base.appendingPathComponent("About You", isDirectory: true)
        let previousSetup = SetupModel.folderOverride, previousAbout = AgentBriefing.folderOverride
        SetupModel.folderOverride = setupFolder; AgentBriefing.folderOverride = aboutFolder
        defer { SetupModel.folderOverride = previousSetup; AgentBriefing.folderOverride = previousAbout }
        do {
            try FileManager.default.createDirectory(at: setupFolder, withIntermediateDirectories: true)
            try Data(#"{"completed":false,"dismissed":true,"firstMessageSent":false,"folderChosen":false,"teammates":["claude","codex"]}"#.utf8).write(to: SetupModel.stateURL)
            let model = SetupModel()
            check(model.state.teammates == ["claude", "codex"] && model.state.dismissed && model.state.resumeStep == nil, "an older setup-state.json (no resume step) keeps its progress")
            try model.setName("Sam", share: false)
            check(SetupModel.resume(model.state, hasName: true) == .connect, "an older file resumes at Connect (no folder step in setup any more)")
        }
        let s = { (teammates: [String], folder: Bool, step: String?) in SetupState(teammates: teammates, folderChosen: folder, resumeStep: step) }
        check(SetupModel.resume(s([], false, nil), hasName: false) == .welcome, "resume: no name starts at Welcome")
        check(SetupModel.resume(s([], false, "name"), hasName: false) == .name, "resume: left on Your name, reopens there")
        check(SetupModel.resume(s([], false, "accounts"), hasName: false) == .welcome, "resume: can't skip past a missing name")
        check(SetupModel.resume(s(["claude"], false, "accounts"), hasName: true) == .connect, "resume: left on Accounts, reopens on Connect")
        check(SetupModel.resume(s([], false, "accounts"), hasName: true) == .team, "resume: Accounts needs a teammate first")
        check(SetupModel.resume(s(["claude"], false, "hello"), hasName: true) == .connect, "resume: the old Say hello step reopens on Connect")
        check(SetupModel.resume(s(["claude"], true, "team"), hasName: true) == .team, "resume: going Back is kept")
        check(SetupModel.resume(s(["claude"], true, "later-step"), hasName: true) == .connect, "resume: an unknown saved step falls back safely")
        do {
            let model = SetupModel()
            check(model.update { $0.dismissed = false; $0.resumeStep = SetupStep.connect.key }, "progress saved on reaching Accounts")
            let before = try Data(contentsOf: SetupModel.stateURL)
            let fake = FakeConnector()
            let accounts = SetupAccounts(connector: fake, installed: { _ in true }, refresh: { true }, now: tick)
            accounts.signIn("codex", details: [], loading: false)
            fake.progress?("Finish signing in to ChatGPT in your browser.")
            fake.ended?(.confirmed)
            check(try Data(contentsOf: SetupModel.stateURL) == before, "returning from sign-in: saved progress is untouched by sign-in")
            let reopened = SetupModel()
            check(reopened.userName == "Sam" && reopened.state.teammates == ["claude", "codex"] && SetupModel.resume(reopened.state, hasName: true) == .connect, "returning from sign-in: name, teammates and step are all still there")
            check(accounts.status("codex", details: [], loading: false) == .signedIn, "returning from sign-in: the confirmed account shows Signed in")
            // Set up later mid-sign-in: what later() does.
            accounts.signIn("claude", details: [], loading: false)
            accounts.cancel()
            check(reopened.update { $0.dismissed = true; $0.resumeStep = SetupStep.connect.key }, "Exit setup saves where setup was")
            let later = SetupModel()
            check(fake.cancels == 1 && later.state.dismissed && SetupModel.resume(later.state, hasName: true) == .connect && later.state.teammates == ["claude", "codex"], "Exit setup mid-sign-in cancels it and setup reopens on Connect")
            let text = String(decoding: try Data(contentsOf: SetupModel.stateURL), as: UTF8.self).lowercased()
            check(!text.contains("signed") && !text.contains("connected"), "sign-in state is never written to setup progress")
        }

        // MARK: A step that can't be saved is never shown (real failure fixture)
        do {
            let model = SetupModel()
            check(model.update { $0.dismissed = false; $0.resumeStep = SetupStep.connect.key }, "save failure: start on Accounts")
            let before = try Data(contentsOf: SetupModel.stateURL)
            let blocked = base.appendingPathComponent("blocked-setup")
            try Data("a file where the Setup folder must be".utf8).write(to: blocked)
            SetupModel.folderOverride = blocked
            let moved = model.update { $0.resumeStep = SetupStep.project.key }
            check(!moved && model.state.resumeStep == SetupStep.connect.key, "save failure: saving the next step fails and the model stays on Accounts")
            let closed = model.update { $0.dismissed = true; $0.resumeStep = SetupStep.connect.key }
            check(!closed && !model.state.dismissed, "save failure: Exit setup's save fails and nothing is marked dismissed")
            SetupModel.folderOverride = setupFolder
            check(try Data(contentsOf: SetupModel.stateURL) == before && SetupModel.resume(SetupModel().state, hasName: true) == .connect, "save failure: saved progress is untouched and still reopens on Connect")
            check(model.update { $0.resumeStep = SetupStep.project.key } && SetupModel().state.resumeStep == SetupStep.project.key, "save failure: once saving works again, moving on saves")
            check(SetupModel.resume(SetupState(teammates: ["claude"], resumeStep: "project"), hasName: true) == .project, "save failure: the restored step resumes")
        }
        let onboardingText = (try? String(contentsOfFile: "Sources/Silkwire/Onboarding.swift", encoding: .utf8)) ?? ""
        func body(of signature: String) -> String {
            guard let start = onboardingText.range(of: signature), let end = onboardingText.range(of: "\n    }\n", range: start.upperBound..<onboardingText.endIndex) else { return "" }
            return String(onboardingText[start.lowerBound..<end.upperBound])
        }
        let go = body(of: "@discardableResult private func go(_ next: SetupStep) -> Bool {"), later = body(of: "private func exitSetup() {")
        check(go.hasPrefix("@discardableResult private func go") && go.contains("guard setup.update({") && go.contains("}) else { problem = Self.saveProblem; return false }") && go.range(of: "guard setup.update")!.lowerBound < go.range(of: "step = next")!.lowerBound, "save failure: go() saves before it changes the step, and shows the problem otherwise")
        check(later.contains("guard saved || exitUnsaved") && later.range(of: "guard saved")!.lowerBound < later.range(of: "dismiss()")!.lowerBound, "save failure: Exit setup doesn't close silently when it can't save")
        check(onboardingText.contains("/// Saves the Projects folder location only. No read grant: that stays in Permissions.") && !onboardingText.contains("makeReadGrant"), "the Projects folder saves the location without a read grant")
        check(OnboardingView.exitProblem.contains("Exit setup again") && OnboardingView.saveProblem.contains("stayed on this step"), "save failure: plain words for both cases")

        // MARK: The setup picture is a web, not a radar (Jason, Nov 15)
        let silk = SetupWeb.silk(center: CGPoint(x: 150, y: 150))
        let silkBox = silk.boundingRect
        check(!silk.isEmpty && silkBox.width > 240 && silkBox.width < 320 && abs(silkBox.midX - 150) < 20, "setup web: spokes and threads drawn around you, about the old picture's size")
        check(SetupWeb.silkSpokes >= 6 && SetupWeb.silkRings.count == 3 && Set(SetupWeb.silkJitter).count > 1, "setup web: several spokes, three rings, slightly uneven like real silk")
        check(!onboardingText.contains("ForEach(1..<4) { ring in Circle()"), "setup web: the old concentric radar rings are gone")

        // MARK: Codex sign-in says where it stopped, and falls back to `codex login` (Nov 15 MacBook)
        check(NativeProviderSetup.codexStatusIsChatGPT(exitCode: 0, output: "Logged in using ChatGPT"), "codex status: a ChatGPT sign-in counts")
        check(!NativeProviderSetup.codexStatusIsChatGPT(exitCode: 1, output: "Not logged in"), "codex status: not logged in doesn't count")
        check(!NativeProviderSetup.codexStatusIsChatGPT(exitCode: 0, output: "Logged in using an API key"), "codex status: an API key isn't a ChatGPT sign-in")
        let stepTexts = [NativeProviderSetup.CodexStep.launch, .handshake, .browser, .timedOut, .notConfirmed].map { NativeProviderSetup.codexFailureText($0) }
        check(Set(stepTexts).count == stepTexts.count, "codex sign-in: each kind of failure has its own plain words")
        check(stepTexts.allSatisfy { !$0.contains("CLI") && !$0.lowercased().contains("terminal") }, "codex sign-in: failures never send you to Terminal or a CLI")
        let providerSource = (try? String(contentsOfFile: "Sources/Silkwire/NativeProviderSetup.swift", encoding: .utf8)) ?? ""
        check(providerSource.contains("arguments: [\"login\"]") && providerSource.contains("[.launch, .handshake, .loginStart, .closed].contains(step)"), "codex sign-in: falls back to the official codex login only when the in-app sign-in failed before the browser")

        // MARK: Never sends the first message
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [root.appendingPathComponent("Sources/Silkwire/Onboarding.swift"), URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Sources/Silkwire/Onboarding.swift")]
        if let onboarding = candidates.lazy.compactMap({ try? String(contentsOf: $0, encoding: .utf8) }).first,
           let accountsSource = try? String(contentsOf: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Sources/Silkwire/SetupAccounts.swift"), encoding: .utf8) {
            check(!onboarding.contains("store.send(") && !onboarding.contains(".send()") && !onboarding.contains("setDraft("), "setup never calls send and writes no draft: the room opens with nothing sent (onboarding-picker-1)")
            check(!accountsSource.contains("ConversationStore") && !accountsSource.replacingOccurrences(of: "objectWillChange.send()", with: "").contains("send(") && !accountsSource.contains("recoverAgent") && !accountsSource.contains("connect("), "account sign-in can't send, connect a room or reach the store")
        } else { check(false, "setup sources readable from the repository root") }

        print("\(failures == 0 ? "PASS" : "FAIL"): \(checks - failures)/\(checks) onboarding connection checks; fake connectors and a mock official tool only, no real credentials or account changes")
        if failures > 0 { exit(1) }
    }
}
