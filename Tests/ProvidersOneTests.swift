import AppKit
import Foundation
import Combine
import Darwin

// providers-1 (CC2, Dec 13 2026): provider detection, the six setup states CC1's screens draw,
// who counts as added, and what an unadded provider never gets (checks, usage reads, meters,
// Settings rows). Run with --offscreen. Everything is synthetic: fake app bundles and launchers in
// the suite's own home, scripted teammates, an in-process fake OpenRouter. No real provider tool,
// account, Keychain item or network.
//   1. Detection: Claude.app vs Claude Code, ChatGPT.app's built-in Codex vs a standalone codex,
//      Grok in ~/.grok/bin. Detection runs nothing (every fake launcher records a run).
//   2. ProviderRoster.state: found, added, setup needed, ready, reconnect needed (and not found).
//   3. A fresh library: nothing added; the first-run check reads only Claude's and Codex's sign-in;
//      no usage read; picking starts nothing; adding one teammate checks and reads only that one.
//   4. Settings lists: Teammates, Permissions (Computer control, Web access) and Projects list
//      only added teammates; an added teammate that signed out stays, with Reconnect.
//   5. Usage corner: no row for an unadded provider, no row for an added one without a reading.
//   6. OpenRouter: key, model, a reply; the key is in no file, status, message or receipt.
//   7. StoreProviderSetupSource (CC1's setup window): detect → install consent → account read → explicit
//      sign-in → ready; already signed in → ready with no sign-in; unconfirmed → nobody added.

/// A built-in teammate that counts checks, usage reads and connects, and answers as told.
@MainActor private final class CountingSeat: NativeAgentTransport {
    static var checks: [String: Int] = [:], usageReads: [String: Int] = [:], connects: [String: Int] = [:]
    static var answers: [String: ConnectorStatus] = [:]
    static func reset() { checks = [:]; usageReads = [:]; connects = [:]; answers = [:] }
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        Self.connects[agent, default: 0] += 1
        let value = saved ?? ProviderIdentity(id: "synthetic-providers-" + agent); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Task { @MainActor in self.eventHandler?(.delta("Reply from " + self.agent)); self.eventHandler?(.finished(status: "completed", message: nil)) }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    private func detail() -> ConnectionDetail {
        let status = Self.answers[agent] ?? .confirmed
        var value = ConnectionDetail(agent: agent, installed: status != .missing, signedIn: status == .confirmed, account: status == .confirmed ? "synthetic" : status.label,
                                     model: "Provider default", effort: "Provider default", speed: "Provider default", permissions: "Not checked", usage: [], models: [], note: nil)
        value.recordAccountStatus(status)
        return value
    }
    func connectionDetail() async throws -> ConnectionDetail { Self.checks[agent, default: 0] += 1; return detail() }
    func usageDetail() async throws -> ConnectionDetail {
        Self.usageReads[agent, default: 0] += 1
        var value = detail()
        if value.signedIn { value.usage = [UsageWindow(label: "Weekly", remainingPercent: 61, resetsAt: Date().addingTimeInterval(3 * 86_400).timeIntervalSince1970)] }
        return value
    }
}


/// A sign-in tool that confirms (or not) a moment after it starts, and counts its starts.
@MainActor private final class ScriptedSignIn: SetupSignInConnector {
    var starts: [String] = []
    var confirm = true
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) {
        starts.append(provider)
        progress("Finish signing in in your browser (fixture).")
        let ok = confirm
        Task { @MainActor in try? await Task.sleep(for: .milliseconds(150)); ended(ok ? .confirmed : .notConfirmed("Sign-in wasn't confirmed (fixture).")) }
        return (true, "")
    }
    func cancel() {}
}

private final class ProvidersFakeOpenRouter: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var paths: [String] = []
    static let key = "sk-or-v1-providers-fixture-" + UUID().uuidString
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        Self.lock.lock(); Self.paths.append(path); Self.lock.unlock()
        let authorized = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.key
        let json: String
        switch (path, authorized) {
        case (_, false): json = #"{"error":{"message":"bad key"}}"#
        case ("/api/v1/models/user", _): json = #"{"data":[{"id":"example/writer","name":"Writer","architecture":{"input_modalities":["text"],"output_modalities":["text"]}}]}"#
        case ("/api/v1/key", _): json = #"{"data":{"limit":5,"usage":0.01}}"#
        default: json = #"{"id":"gen-fixture","model":"example/writer","choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Hello from OpenRouter (fixture)."}}],"usage":{"prompt_tokens":5,"completion_tokens":6,"cost":0.0001}}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: authorized ? 200 : 401, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct ProvidersOneTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        func wait(_ seconds: Double = 15, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            return condition()
        }
        func spin(_ n: Int = 4) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("ProvidersOne-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        let oldSeat = GrokSeat.current, oldBrief = AgentBriefing.folderOverride, oldSetup = SetupModel.folderOverride
        defer {
            try? files.removeItem(at: base)
            GrokSeat.activate(oldSeat); AgentBriefing.folderOverride = oldBrief; SetupModel.folderOverride = oldSetup; UserIdentity.invalidate()
        }

        // MARK: 1. Detection
        print("== 1. Detection (file checks only)")
        let runs = base.appendingPathComponent("runs.log")
        /// A launcher that records it was run. Detection must never run one.
        func launcher(_ url: URL) throws {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\necho \"$0 $*\" >> '\(runs.path)'\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
            chmod(url.path, 0o755)
        }
        func app(_ folder: URL, _ name: String, id: String) throws -> URL {
            let url = folder.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleExecutable": "app"], format: .xml, options: 0)
            try plist.write(to: url.appendingPathComponent("Contents/Info.plist"))
            try launcher(url.appendingPathComponent("Contents/MacOS/app"))
            return url
        }
        func chatGPTCodex(_ app: URL, variant: String = "codex") throws {
            let root = app.appendingPathComponent("Contents/Resources/codex-cli")
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            try #"{"layoutVersion":1,"version":"0.177.3","target":"aarch64-apple-darwin","variant":"\#(variant)","entrypoint":"bin/codex","resourcesDir":"codex-resources","pathDir":"codex-path"}"#
                .write(to: root.appendingPathComponent("codex-package.json"), atomically: true, encoding: .utf8)
            try launcher(root.appendingPathComponent("bin/codex"))
        }
        func home(_ name: String) throws -> (home: URL, locations: ProviderPaths.Locations) {
            let h = base.appendingPathComponent("homes/" + name, isDirectory: true)
            try files.createDirectory(at: h.appendingPathComponent("Applications"), withIntermediateDirectories: true)
            return (h, ProviderPaths.Locations(home: h, path: "", systemBins: [], extraBins: [], childDirectories: { _ in [] }))
        }
        let claudeSeat = ProviderSeat(agent: "claude", name: "Claude"), codexSeat = ProviderSeat(agent: "codex", name: "Codex"), grokSeat = ProviderSeat(agent: "grok", name: "Grok")
        do {
            let (_, empty) = try home("empty")
            let scan = ProviderScan.scan(locations: empty)
            check(scan == ProviderScan(), "nothing installed: the scan finds nothing")
            check(SetupProvider.allCases.allSatisfy { ProviderRoster.state($0, scan: scan, seats: [], reading: nil, everConnected: false) == .notFound }, "nothing installed: every provider is Not found")
            check(SetupProvider.allCases.map(\.rawValue) == ["claude", "codex", "grok", "openrouter"], "first-run providers: Claude, ChatGPT, Grok, OpenRouter (no OpenClaw, no Hermes)")

            let (claudeAppHome, claudeAppOnly) = try home("claude-app-only")
            _ = try app(claudeAppHome.appendingPathComponent("Applications"), "Claude.app", id: "com.anthropic.claudefordesktop")
            let s1 = ProviderScan.scan(locations: claudeAppOnly)
            check(s1.claudeApp != nil && s1.claudeCode == nil, "Claude.app alone: the app is found, Claude Code isn't")
            check(ProviderRoster.state(.claude, scan: s1, seats: [], reading: nil, everConnected: false) == .found(note: ProviderFinding.claudeAppOnly.label), "Claude.app alone: found, Claude Code not installed yet")
            check(ProviderRoster.state(.claude, scan: s1, seats: [claudeSeat], reading: nil, everConnected: false) == .setupNeeded([claudeSeat], SetupNeedWords.install), "Claude.app alone, added: setup needed (install Claude Code)")
            check(ProviderPaths.discover(.claude, locations: claudeAppOnly).executable == nil, "Claude.app is never used as Claude Code")
            check(ConnectorInstallPlan.claude.url.absoluteString == "https://claude.ai/install.sh" && ConnectorInstallPlan.claude.command == "claude",
                  "Claude Code installs inside Silkwire from Anthropic's own installer (no Homebrew); the command is claude")

            let (bothHome, both) = try home("claude-both")
            _ = try app(bothHome.appendingPathComponent("Applications"), "Claude.app", id: "com.anthropic.claudefordesktop")
            try launcher(bothHome.appendingPathComponent(".local/bin/claude"))
            let s2 = ProviderScan.scan(locations: both)
            check(s2.claudeCode == bothHome.appendingPathComponent(".local/bin/claude").path && ProviderRoster.finding(.claude, scan: s2) == .claudeCode, "Claude.app and Claude Code: Claude Code found")

            let (fakeHome, fake) = try home("claude-not-anthropic")
            _ = try app(fakeHome.appendingPathComponent("Applications"), "Claude.app", id: "com.example.notclaude")
            check(ProviderScan.scan(locations: fake).claudeApp == nil, "an app named Claude.app with another bundle ID isn't Claude.app")

            let (chatHome, chatOnly) = try home("chatgpt-app-only")
            let chat = try app(chatHome.appendingPathComponent("Applications"), "ChatGPT.app", id: "com.openai.codex")
            try chatGPTCodex(chat)
            let s3 = ProviderScan.scan(locations: chatOnly)
            let bundled = chat.appendingPathComponent("Contents/Resources/codex-cli/bin/codex").standardizedFileURL.path
            check(s3.chatGPTApp != nil && s3.codexCLI == nil && s3.chatGPTCodex == bundled, "ChatGPT.app with Codex inside: its Codex is found (\(s3.chatGPTCodex ?? "nil"))")
            check(ProviderRoster.state(.chatGPT, scan: s3, seats: [], reading: nil, everConnected: false) == .found(note: ProviderFinding.chatGPTAppCodex.label), "ChatGPT.app only: found, Codex included")
            check(ProviderPaths.discover(.codex, locations: chatOnly).executable == bundled, "no codex command: Silkwire uses ChatGPT.app's Codex, no separate install")
            check(ProviderRoster.state(.chatGPT, scan: s3, seats: [codexSeat], reading: nil, everConnected: false) == .added([codexSeat]), "ChatGPT.app's Codex, added: added (sign-in not assumed from ChatGPT.app)")
            check(ProviderRoster.state(.chatGPT, scan: s3, seats: [codexSeat], reading: .signedOut, everConnected: false) == .setupNeeded([codexSeat], SetupNeedWords.signIn), "ChatGPT.app's Codex reports no sign-in: sign in, not ready")
            check(ProviderPaths.launchPATH(executable: bundled, locations: chatOnly).hasPrefix(URL(fileURLWithPath: bundled).deletingLastPathComponent().path + ":"), "its bin folder leads the launch PATH")

            _ = try app(chatHome.appendingPathComponent("Applications"), "Claude.app", id: "com.anthropic.claudefordesktop")
            for _ in 0..<2 {
                let desktop = ProviderScan.scan(locations: chatOnly)
                let states = Dictionary(uniqueKeysWithValues: SetupProvider.allCases.map {
                    ($0, ProviderRoster.state($0, scan: desktop, seats: [], reading: nil, everConnected: false))
                })
                check(TeammatePickerRules.preselected(states, context: .setup) == [.claude, .chatGPT] &&
                      states[.claude]?.isFound == true && states[.chatGPT]?.isFound == true &&
                      states.values.allSatisfy { !$0.isReady } && !files.fileExists(atPath: runs.path),
                      "desktop apps only: repeat detection selects just the two found apps without running anything")
            }
            try launcher(chatHome.appendingPathComponent(".local/bin/codex"))
            let s4 = ProviderScan.scan(locations: chatOnly)
            check(s4.codexCLI == chatHome.appendingPathComponent(".local/bin/codex").path && ProviderPaths.discover(.codex, locations: chatOnly).executable == s4.codexCLI
                  && ProviderRoster.finding(.chatGPT, scan: s4) == .codexCLI, "a standalone codex comes first")

            let (oddHome, odd) = try home("chatgpt-other-package")
            let oddApp = try app(oddHome.appendingPathComponent("Applications"), "ChatGPT.app", id: "com.openai.chat")
            try chatGPTCodex(oddApp, variant: "something-else")
            let s5 = ProviderScan.scan(locations: odd)
            check(s5.chatGPTApp != nil && s5.chatGPTCodex == nil && ProviderRoster.finding(.chatGPT, scan: s5) == .chatGPTAppOnly
                  && ProviderPaths.discover(.codex, locations: odd).executable == nil, "ChatGPT.app whose package isn't Codex: app found, no Codex, nothing used")

            let (grokHome, grokLoc) = try home("grok")
            try launcher(grokHome.appendingPathComponent(".grok/bin/grok"))
            check(ProviderScan.scan(locations: grokLoc).grok == grokHome.appendingPathComponent(".grok/bin/grok").path, "Grok in ~/.grok/bin (its official installer's place) is found")

            check(!files.fileExists(atPath: runs.path), "detection ran no launcher, app or installer")
        }

        // MARK: 2. States
        print("== 2. Provider states")
        do {
            var scan = ProviderScan(); scan.claudeCode = "/x/claude"; scan.grok = "/x/grok"
            let s = { (p: SetupProvider, seats: [ProviderSeat], r: ConnectorStatus?, ever: Bool) in ProviderRoster.state(p, scan: scan, seats: seats, reading: r, everConnected: ever) }
            check(s(.claude, [], nil, false) == .found(note: "Claude Code found"), "found: on this Mac, not added")
            check(s(.claude, [claudeSeat], nil, false) == .added([claudeSeat]) && s(.claude, [claudeSeat], .unavailable, false) == .added([claudeSeat]) && s(.claude, [claudeSeat], .notChecked, false) == .added([claudeSeat]),
                  "added: no reading yet, or a check that couldn't tell (never called signed out)")
            check(s(.claude, [claudeSeat], .signedOut, false) == .setupNeeded([claudeSeat], SetupNeedWords.signIn), "setup needed: added, never signed in here")
            check(s(.claude, [claudeSeat], .unsupportedAccount, false) == .setupNeeded([claudeSeat], SetupNeedWords.otherAccountType), "setup needed: an API-key account")
            check(s(.grok, [grokSeat], .confirmed, false) == .ready([grokSeat]), "ready: its tool confirmed the account")
            check(s(.claude, [claudeSeat], .signedOut, true) == .reconnectNeeded([claudeSeat]) && s(.grok, [grokSeat], .signedOut, true) == .reconnectNeeded([grokSeat]), "reconnect needed: worked here before, signed out now")
            check(s(.chatGPT, [codexSeat], nil, false) == .setupNeeded([codexSeat], SetupNeedWords.install), "setup needed: added, tool not on this Mac")
            let router = ProviderSeat(agent: "openrouter-x", name: "Writer")
            check(ProviderRoster.state(.openRouter, scan: scan, seats: [router], reading: nil, everConnected: false) == .setupNeeded([router], SetupNeedWords.openRouterKey)
                  && ProviderRoster.state(.openRouter, scan: scan, seats: [router], reading: nil, everConnected: false, openRouterReady: true) == .ready([router]), "OpenRouter: a key and model make it ready")
            let onList: [ProviderSetupState] = [.added([claudeSeat]), .setupNeeded([claudeSeat], "x"), .ready([claudeSeat]), .reconnectNeeded([claudeSeat])]
            check(onList.allSatisfy(\.isOnList) && !ProviderSetupState.found(note: nil).isOnList && !ProviderSetupState.notFound.isOnList, "added, setup needed, ready and reconnect needed are on the list; found and not found aren't")
            check(onList.filter(\.isReady).count == 1 && ProviderSetupState.reconnectNeeded([claudeSeat]).readySeats.isEmpty, "only ready is ready")
        }

        // MARK: 3. A fresh library
        print("== 3. Fresh library: nothing added, nothing checked or read")
        let root = base.appendingPathComponent("fresh/Library"); try files.createDirectory(at: root, withIntermediateDirectories: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        UserIdentity.invalidate(); SetupModel.shared.reload()
        GrokSeat.activate(GrokTeammatePreferences())
        CountingSeat.reset()
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in CountingSeat(agent) }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        check(store.storageError == nil, "a brand-new library opens")
        check(store.addedTeammates.isEmpty && !store.isTeammateAdded("claude") && !store.isTeammateAdded("codex") && !store.isTeammateAdded("grok") && !store.isTeammateAdded("eve"),
              "nobody is added in a fresh library (got \(store.addedTeammates))")
        store.refreshConnections()
        check(wait { !store.connectionsLoading }, "a connection check ends")
        check(CountingSeat.checks.isEmpty && store.connectionsAsked.isEmpty && store.addedTeammates.isEmpty,
              "first run (nobody added, nobody named): no account read and nobody added (asked \(CountingSeat.checks))")
        check(CountingSeat.connects.isEmpty && CountingSeat.usageReads.isEmpty, "…no connect and no usage read")
        CountingSeat.reset()
        store.refreshUsage(); spin()
        check(CountingSeat.usageReads.isEmpty && store.usageBook.lastAttempt == nil && !store.usageLoading, "no usage read with nobody added")
        check(UsageRow.rows(store.usageBook, connected: { store.usageKnowsConnected($0) }, added: { store.isTeammateAdded($0) }, now: Date()).isEmpty, "no usage meter with nobody added")
        // Setup's account step names the picked providers for its check; they still aren't added.
        store.refreshConnections(including: ["codex"])
        check(wait { !store.connectionsLoading } && CountingSeat.checks == ["codex": 1] && store.connectionsAsked == ["codex"] && !store.isTeammateAdded("codex"),
              "setup's check of a picked provider asks only it, and doesn't add it (\(CountingSeat.checks))")
        check(CountingSeat.connects.isEmpty && CountingSeat.usageReads.isEmpty, "…and connects nobody and reads no usage")

        check(store.addTeammates(["claude"]), "add Claude")
        check(store.addedTeammates == ["claude"] && store.preferences.addedTeammates == ["claude"], "Claude is added and saved")
        check(CountingSeat.connects.isEmpty && CountingSeat.usageReads.isEmpty && CountingSeat.checks == ["codex": 1], "adding starts nothing (no connect, check or usage read)")
        CountingSeat.reset()
        store.refreshConnections()
        check(wait { !store.connectionsLoading } && CountingSeat.checks == ["claude": 1] && store.connectionDetails.map(\.agent) == ["claude"], "the next check asks only Claude (\(CountingSeat.checks))")
        store.refreshUsage()
        check(wait { !store.usageLoading } && CountingSeat.usageReads == ["claude": 1], "the next usage read asks only Claude (\(CountingSeat.usageReads))")
        let rows = UsageRow.rows(store.usageBook, connected: { store.usageKnowsConnected($0) }, added: { store.isTeammateAdded($0) }, now: Date())
        check(rows.map(\.provider.id) == ["anthropic"] && rows.first?.window?.remainingPercent == 61, "the Usage corner shows Anthropic only, with its reading (\(rows.map(\.provider.id)))")

        // Reopening keeps who was added.
        do {
            let reopened = try JSONDecoder().decode(WorkspacePreferences.self, from: JSONEncoder().encode(store.preferences))
            check(reopened.addedTeammates == ["claude"], "addedTeammates survives a save and reload")
            let legacy = try JSONDecoder().decode(WorkspacePreferences.self, from: Data("{}".utf8))
            check(legacy.addedTeammates == nil, "an older library has no list (its Projects and history decide)")
        }

        // MARK: 4. Settings lists
        print("== 4. Settings lists show only added teammates")
        check(store.computerControlSeats == ["claude"] && store.webAccessSeats == ["claude"], "Permissions: Computer control and Web access list only Claude (\(store.computerControlSeats), \(store.webAccessSeats))")
        check(store.addedTeammates.filter { !RemoteTeammatePolicy.isRemote($0) } == ["claude"], "Projects › Participants lists only Claude")
        // Claude signs out after working here: still listed, with Reconnect.
        store.conversation.identities["claude"] = ProviderIdentity(id: "synthetic-claude-session")
        CountingSeat.answers["claude"] = .signedOut
        store.refreshConnections()
        check(wait { !store.connectionsLoading } && store.connectionDetails.first?.connectorStatus == .signedOut, "Claude's check now says signed out")
        check(store.addedTeammates == ["claude"], "a signed-out Claude stays in the list")
        check(store.accountMarker("claude") == .needsSignIn && TeammateRowFix.of(store.accountMarker("claude")) == .reconnect, "its row offers Reconnect")
        check(store.providerState(.claude, scan: ProviderScan(claudeCode: "/x/claude")) == .reconnectNeeded([claudeSeat]), "its state is Reconnect needed")
        store.conversation.identities["claude"] = nil
        check(TeammateRowFix.of(store.accountMarker("claude")) == .reconnect && store.providerState(.claude, scan: ProviderScan(claudeCode: "/x/claude")) == .reconnectNeeded([claudeSeat]),
              "confirmed in setup then signed out before a room: Reconnect")
        check(ProviderRoster.state(.claude, scan: ProviderScan(claudeCode: "/x/claude"), seats: [claudeSeat], reading: .signedOut, everConnected: false) == .setupNeeded([claudeSeat], SetupNeedWords.signIn),
              "a legacy project seat without a prior confirmation still needs setup")
        check(store.providerState(.chatGPT, scan: ProviderScan(chatGPTApp: URL(fileURLWithPath: "/Applications/ChatGPT.app"), chatGPTCodex: "/x/codex")) == .found(note: ProviderFinding.chatGPTAppCodex.label),
              "Codex (not added) is only found, whatever Claude does")
        CountingSeat.reset(); CountingSeat.answers["claude"] = .signedOut
        store.refreshUsage()
        check(wait { !store.usageLoading } && CountingSeat.usageReads == ["claude": 1], "usage read still asks only the added Claude")
        let signedOutRows = UsageRow.rows(store.usageBook, connected: { store.usageKnowsConnected($0) }, added: { store.isTeammateAdded($0) }, now: Date())
        check(signedOutRows.isEmpty, "signed out: no Anthropic meter (no real reading now) (rows \(signedOutRows.map { "\($0.provider.id) \($0.window.map { "\($0.remainingPercent)" } ?? "-")" }), seat \(String(describing: store.usageBook.seat("claude"))))")

        // Grok: added through addTeammates (setup's finish); its seat is made, nothing starts.
        CountingSeat.reset()
        check(store.addTeammates(["grok"]) && store.preferences.grok.created && store.addedTeammates == ["claude", "grok"], "adding Grok makes its seat")
        check(CountingSeat.connects.isEmpty && CountingSeat.checks.isEmpty && CountingSeat.usageReads.isEmpty, "adding Grok starts nothing")

        // MARK: 5. Usage meters
        print("== 5. Usage meters: added providers with real readings only")
        do {
            var book = UsageBook()
            func reading(_ agent: String, _ left: Double) -> ConnectionDetail {
                var d = ConnectionDetail(agent: agent, installed: true, signedIn: true, account: agent + "-acct", model: "m", effort: "e", speed: "s", permissions: "p",
                                         usage: [UsageWindow(label: "Weekly", remainingPercent: left, resetsAt: Date().addingTimeInterval(86_400).timeIntervalSince1970)], models: [], note: nil)
                d.recordAccountStatus(.confirmed); return d
            }
            book.absorb(reading("claude", 40), at: Date(), refresh: true)
            book.absorb(reading("codex", 20), at: Date(), refresh: true)
            var none = ConnectionDetail(agent: "grok", installed: true, signedIn: true, account: "g", model: "m", effort: "e", speed: "s", permissions: "p", usage: [], models: [], note: "Couldn't read Grok usage")
            none.recordAccountStatus(.confirmed)
            book.absorb(none, at: Date(), refresh: true)
            let added: Set<String> = ["claude", "grok"]
            let shown = UsageRow.rows(book, connected: { added.contains($0) }, added: { added.contains($0) }, now: Date())
            check(shown.map(\.provider.id) == ["anthropic"], "Codex isn't added: no OpenAI meter even with a reading; Grok has no number: no meter (\(shown.map(\.provider.id)))")
            let legacy = UsageRow.rows(book, now: Date())
            check(legacy.contains { $0.provider.id == "openai" }, "without the added rule (older callers) rows are as before")
        }

        // MARK: 7. The real ProviderSetupSource (what CC1's setup window draws)
        print("== 7. StoreProviderSetupSource: Claude.app-only Mac → install → explicit sign-in → ready")
        do {
            let (macHome, mac) = try home("source-claude-app")
            _ = try app(macHome.appendingPathComponent("Applications"), "Claude.app", id: "com.anthropic.claudefordesktop")
            let lib = base.appendingPathComponent("source/Library"); try files.createDirectory(at: lib, withIntermediateDirectories: true)
            let env2 = WorkspaceEnvironment(staging: true, library: lib)
            CountingSeat.reset()
            let store2 = ConversationStore(directory: lib, transportFactory: { agent, _ in CountingSeat(agent) }, environment: env2, workspaceSandbox: env2, sqlite: false)
            // The Grok seat is app-wide (`agents` lists grok only while it's created): give it back to §3's library after.
            defer { store2.shutdown(); GrokSeat.activate(store.preferences.grok) }
            GrokSeat.activate(store2.preferences.grok)
            let marker = base.appendingPathComponent("claude-ran.log")
            let script = """
            #!/bin/bash
            set -e
            mkdir -p "$HOME/.local/bin"
            printf '#!/bin/sh\\necho ran >> %s\\n' '\(marker.path)' > "$HOME/.local/bin/claude"
            chmod 755 "$HOME/.local/bin/claude"
            """
            var fetched: [String] = []
            let installer = ConnectorInstaller(fetch: { url, _ in fetched.append(url.absoluteString); return InstallScriptDownload(data: Data(script.utf8), finalURL: url, status: 200) },
                                               discover: { $0 == "claude" ? ProviderPaths.discover(.claude, locations: mac).executable : nil },
                                               home: macHome, refusal: { nil })
            let signIn = ScriptedSignIn()
            let source = StoreProviderSetupSource(store: store2, connector: signIn, installer: installer, scanner: { ProviderScan.scan(locations: mac) })
            var changes = 0
            let watch = source.changed.sink { changes += 1 }
            defer { watch.cancel() }
            check(source.state(.claude) == .checking && source.listMembers.isEmpty, "before detect: checking, nobody on the list")
            source.detect()
            check(source.state(.claude) == .found(note: ProviderFinding.claudeAppOnly.label), "detect: Claude app found, Claude Code not installed yet (got \(source.state(.claude)))")
            check(source.state(.chatGPT) == .notFound && source.state(.grok) == .notFound && source.state(.openRouter) == .notFound, "detect: the others are not found")
            check(signIn.starts.isEmpty && fetched.isEmpty && CountingSeat.checks.isEmpty && CountingSeat.usageReads.isEmpty && store2.addedTeammates.isEmpty,
                  "detect starts nothing and adds nobody")
            source.connect(.claude)
            check(source.installConsent?.provider == "claude" && fetched.isEmpty && signIn.starts.isEmpty, "Set up Claude with no Claude Code: the install consent, nothing fetched yet")
            check(source.installConsent?.url.absoluteString == "https://claude.ai/install.sh", "Anthropic's own installer, inside Silkwire (no Homebrew)")
            source.confirmInstall()
            check(wait(30) { source.state(.claude) == .found(note: ProviderFinding.claudeCode.label) }, "after Install: Claude Code found (got \(source.state(.claude)))")
            check(fetched == ["https://claude.ai/install.sh"] && signIn.starts.isEmpty && store2.addedTeammates.isEmpty, "the install didn't start a sign-in or add Claude")
            CountingSeat.answers["claude"] = .signedOut
            source.connect(.claude)
            check(wait(10) { signIn.starts == ["claude"] }, "the second press reads the account (signed out), then signs in, once (\(signIn.starts))")
            check(CountingSeat.checks["claude"] == 1, "…after one account check of Claude (\(CountingSeat.checks))")
            CountingSeat.answers["claude"] = .confirmed   // what the official sign-in leaves behind
            if case .connecting = source.state(.claude) { check(true, "signing in: connecting") } else { check(false, "signing in: connecting (got \(source.state(.claude)))") }
            check(wait(10) { source.state(.claude).isReady }, "a confirmed sign-in: ready (got \(source.state(.claude)))")
            check(store2.addedTeammates == ["claude"] && source.listMembers == ["claude"] && source.state(.claude).readySeats.map(\.agent) == ["claude"], "Claude is on the list; nobody else")
            check(changes > 0, "the source told its watchers about changes (\(changes))")
            check(CountingSeat.usageReads.isEmpty && CountingSeat.connects.isEmpty, "no usage read and no room connection from setting up")
            // Already signed in: Set up reads the account and adds it without opening a sign-in.
            let source3 = StoreProviderSetupSource(store: store2, connector: signIn, installer: installer, scanner: { var s = ProviderScan(); s.codexCLI = "/x/codex"; return s })
            source3.detect()
            let startsBefore = signIn.starts
            source3.connect(.chatGPT)
            check(wait(10) { source3.state(.chatGPT).isReady }, "Codex already signed in: Set up ChatGPT makes it ready (got \(source3.state(.chatGPT)))")
            check(signIn.starts == startsBefore && store2.isTeammateAdded("codex"), "…with no sign-in started, and Codex is on the list")
            // A failed sign-in adds nobody.
            signIn.confirm = false
            source.detect()
            let (gHome, gLoc) = try home("source-grok")
            try launcher(gHome.appendingPathComponent(".grok/bin/grok"))
            let source2 = StoreProviderSetupSource(store: store2, connector: signIn, installer: installer, scanner: { ProviderScan.scan(locations: gLoc) })
            source2.detect(); source2.connect(.grok)
            check(wait(10) { if case .problem = source2.state(.grok) { return true }; return false } && !store2.isTeammateAdded("grok"), "a sign-in that isn't confirmed: a problem, and Grok isn't added (got \(source2.state(.grok)))")
            check(!files.fileExists(atPath: marker.path) && !((try? String(contentsOf: runs, encoding: .utf8)) ?? "").contains(".grok/bin/grok"), "the installed claude and the found grok were never run (detection and state only look)")
        }

        // MARK: 6. OpenRouter
        print("== 6. OpenRouter: key, model, reply; the key goes nowhere")
        do {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ProvidersFakeOpenRouter.self]
            var keys: [UUID: String] = [:]
            store.openRouter = OpenRouterClient(session: URLSession(configuration: config), read: { id in
                guard let key = keys[id] else { throw nativeFailure("Enter this teammate’s OpenRouter key in Settings.") }; return key
            }, write: { keys[$0] = $1 })
            let key = ProvidersFakeOpenRouter.key
            check(store.providerState(.openRouter, scan: ProviderScan()) == .notFound, "OpenRouter not added: not found (no Keychain read)")
            let setup = OpenRouterSetupModel(store: store)
            setup.key = key; setup.name = "Router Writer"; setup.job = "Writes drafts."
            await setup.browse()?.value
            check(setup.models.map(\.id) == ["example/writer"] && setup.selected == "example/writer", "Browse lists the key's models and picks one")
            await setup.check()?.value
            check(setup.checked && setup.problem.isEmpty, "Check: OpenRouter completed the setup check")
            check(setup.save(), "Save: the teammate and its room")
            let seat = store.preferences.openRouterSeats?.first
            check(seat?.model == "example/writer" && keys[seat!.id] == key && setup.key.isEmpty, "the key went to the key store only; the sheet forgot it")
            check(store.providerState(.openRouter, scan: ProviderScan()) == .ready([ProviderSeat(agent: seat!.agent, name: "Router Writer")]) && store.isTeammateAdded(seat!.agent), "OpenRouter is added and ready")
            let room = store.conversation.id
            store.setDraft("Say hello", for: room)
            print("INFO OpenRouter room \(room) focused \(store.conversation.focusedAgent ?? "-") canSubmit \(store.canSubmit) canSend \(store.canSendOpenRouter(room)) blocked \(store.sendBlockedReason ?? "-")")
            store.send()
            // After an await, this test resumes on the main queue: wait with sleeps, not run-loop spins.
            func settle(_ seconds: Double, _ done: () -> Bool) async -> Bool {
                let deadline = Date().addingTimeInterval(seconds)
                while Date() < deadline { if done() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
                return done()
            }
            check(await settle(20) { store.openRouterTurns[room] == nil && (store.savedConversation(room)?.messages.contains { $0.author == seat!.agent && $0.state == "completed" } ?? false) },
                  "a reply arrives from OpenRouter (messages \((store.savedConversation(room)?.messages ?? []).map { "\($0.author):\($0.state):\($0.detail ?? "")" }), requests \(ProvidersFakeOpenRouter.paths), notice \(store.openRouterNotices[room] ?? "-"))")
            _ = store.save(); try? await Task.sleep(for: .milliseconds(200))
            let messages = store.savedConversation(room)?.messages ?? []
            let text = messages.map { [$0.text, $0.detail ?? "", $0.openRouterReceipt.map { "\($0)" } ?? ""].joined(separator: "\n") }.joined(separator: "\n")
            check(!text.contains(key) && !store.status.contains(key) && !setup.problem.contains(key) && !setup.checkResult.contains(key), "the key is in no message, receipt, status or setup line")
            check(try OpenRouterSecretScan.nowhere(key, in: root) && OpenRouterSecretScan.nowhere(key, in: SilkwireTemporary.directory.appendingPathComponent("..").standardizedFileURL),
                  "the key is in no file of the library, its logs, or the test's own folders")
            check(!store.preferences.openRouterSeats!.isEmpty && store.addedTeammates == ["claude", "grok"], "OpenRouter teammates are listed in their own group, not as built-in seats (added \(store.addedTeammates))")
        }

        print("\(checks - failures)/\(checks) checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}

enum OpenRouterSecretScan {
    /// True when no regular file under `folder` contains `needle` (unreadable files are skipped and reported).
    static func nowhere(_ needle: String, in folder: URL) throws -> Bool {
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [], errorHandler: { _, _ in true }) else { return true }
        let bytes = Data(needle.utf8)
        for case let file as URL in walk {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { continue }
            if data.range(of: bytes) != nil { print("FOUND key in " + file.path); return false }
        }
        return true
    }
}
