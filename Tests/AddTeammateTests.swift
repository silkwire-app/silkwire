import Darwin
import Foundation

// Add a teammate (Dec 1 design, wired): the tile list, the OpenRouter setup states and Cancel.
// Synthetic library, fixture team and a dummy key only. Every OpenRouter call goes to the in-process
// stub below; no real account, Keychain item, live library or installed app is used.

private final class AddRouterStub: URLProtocol {
    static let lock = NSLock()
    static var paths: [String] = []
    static var stopped = 0
    static var status = 200
    /// When true, requests are held unanswered until the task is cancelled.
    static var hold = false
    static let key = "sk-or-v1-add-teammate-dummy-" + UUID().uuidString
    static var captured: [String] { lock.lock(); defer { lock.unlock() }; return paths }
    static var chats: Int { captured.filter { $0 == "/api/v1/chat/completions" }.count }
    static func reset() { lock.lock(); paths = []; stopped = 0; lock.unlock(); status = 200; hold = false }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.lock.lock(); Self.paths.append(url.path); Self.lock.unlock()
        if Self.hold { return }
        let response = HTTPURLResponse(url: url, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let json: String
        switch url.path {
        case "/api/v1/models/user":
            json = #"{"data":[{"id":"example/writer","name":"Writer","architecture":{"input_modalities":["text"],"output_modalities":["text"]}}]}"#
        case "/api/v1/key": json = #"{"data":{"limit":5,"usage":0.01}}"#
        case "/api/v1/chat/completions":
            json = #"{"model":"example/writer","choices":[{"finish_reason":"stop"}],"usage":{"server_tool_use":{"web_search_requests":0},"cost":0.0001}}"#
        default: json = "{}"
        }
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { Self.lock.lock(); Self.stopped += 1; Self.lock.unlock() }
}

@main struct AddTeammateTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }

        // MARK: 1. The tile list (pure, from a team snapshot)

        let firstVisit = AddTeammateTeam(names: ["eve": "Your teammate", "claude": "Claude", "codex": "Codex"], grokCreated: false, localOpenClawAdded: false,
                                         remoteOpenClaw: [], openRouterSeats: [], remoteAvailable: true, openRouterAvailable: true)
        let hedy = "remote-00000000-0000-0000-0000-00000000hedy"
        let yours = AddTeammateTeam(names: ["eve": "Eve", "claude": "Claude", "codex": "Codex", "grok": "Grok", hedy: "Hedy"], grokCreated: true, localOpenClawAdded: true,
                                    remoteOpenClaw: [hedy], openRouterSeats: [], remoteAvailable: true, openRouterAvailable: true)
        let release = AddTeammateTeam(names: ["eve": "Eve", "claude": "Claude", "codex": "Codex"], grokCreated: false, localOpenClawAdded: true,
                                      remoteOpenClaw: [], openRouterSeats: [], remoteAvailable: false, openRouterAvailable: false)
        let releaseFresh = AddTeammateTeam(names: ["eve": "Your teammate", "claude": "Claude", "codex": "Codex"], grokCreated: false, localOpenClawAdded: false,
                                           remoteOpenClaw: [], openRouterSeats: [], remoteAvailable: false, openRouterAvailable: false)

        let tiles = AddTeammateCatalog.tiles(yours)
        check(tiles.map(\.name) == ["Claude", "Hermes", "Codex", "OpenClaw agent", "OpenRouter", "Grok"], "tiles: Claude, Hermes, Codex, OpenClaw agent, OpenRouter, Grok (got \(tiles.map(\.name)))")
        let companies = tiles.map { $0.via.components(separatedBy: " · ").last ?? $0.via }
        check(companies == ["Anthropic", "Nous Research", "OpenAI", "OpenClaw", "OpenRouter", "SpaceXSI"], "tiles listed A–Z by company (got \(companies))")
        check(companies == companies.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }, "company order is alphabetical")
        check(tiles.filter { $0.kind == .openClaw }.count == 1 && !tiles.contains { $0.name.localizedCaseInsensitiveContains("remote") }, "one OpenClaw tile; no separate remote tile")
        check(tiles.first { $0.kind == .hermes }?.state == .future(AddTeammateCatalog.hermesWhy), "Hermes shows as Future, with the design's reason")
        check(tiles.first { $0.kind == .hermes }?.buttonTitle == nil, "Hermes has no button")
        check(tiles.first { $0.kind == .claude }?.state == .onTeam(agent: "claude") && tiles.first { $0.kind == .codex }?.state == .onTeam(agent: "codex"), "Claude and Codex: on your team, open their page")
        check(tiles.first { $0.kind == .grok }?.state == .onTeam(agent: "grok"), "your setup: Grok on your team")
        check(tiles.first { $0.kind == .openClaw }?.state == .add(.chooseOpenClaw, onTeam: ["Eve", "Hedy"]), "your setup: OpenClaw offers Add another, with Eve and Hedy on your team")
        check(tiles.first { $0.kind == .openClaw }?.buttonTitle == "Add another", "your setup: the OpenClaw button says Add another")
        check(tiles.first { $0.kind == .openRouter }?.state == .add(.addOpenRouter, onTeam: []) && tiles.first { $0.kind == .openRouter }?.buttonTitle == "Add OpenRouter", "OpenRouter tile opens OpenRouter setup")

        let fresh = AddTeammateCatalog.tiles(firstVisit)
        check(fresh.first { $0.kind == .grok }?.state == .add(.addGrok, onTeam: []) && fresh.first { $0.kind == .grok }?.buttonTitle == "Add Grok", "first visit: Add Grok opens Grok setup")
        check(fresh.first { $0.kind == .openClaw }?.state == .add(.chooseOpenClaw, onTeam: []) && fresh.first { $0.kind == .openClaw }?.buttonTitle == "Add OpenClaw agent", "first visit: Add OpenClaw agent, nobody listed")
        let freshChoices = AddTeammateCatalog.openClawChoices(firstVisit)
        check(freshChoices.map(\.title) == ["On this Mac", "On another computer"], "OpenClaw choice: this Mac, then another computer")
        check(freshChoices[0].state == .add(.setUpThisMac, onTeam: []) && freshChoices[1].state == .add(.connectAnotherComputer, onTeam: []), "first visit: both OpenClaw places can be added")
        let yourChoices = AddTeammateCatalog.openClawChoices(yours)
        check(yourChoices[0].state == .onTeam(agent: "eve") && yourChoices[0].buttonTitle == nil, "your setup: this Mac already has its one OpenClaw seat (Eve), no Add button")
        check(yourChoices[1].state == .add(.connectAnotherComputer, onTeam: ["Hedy"]), "your setup: another computer still offered, Hedy listed")

        var withSeat = yours; withSeat.openRouterSeats = ["Guide writer"]
        let seatTile = AddTeammateCatalog.tiles(withSeat).first { $0.kind == .openRouter }
        check(seatTile?.state == .add(.addOpenRouter, onTeam: ["Guide writer"]) && seatTile?.buttonTitle == "Add another", "an OpenRouter seat: Add another, seat listed")

        // A build that can't connect another computer or set up OpenRouter: Future, never a dead button.
        let rel = AddTeammateCatalog.tiles(release)
        check(rel.first { $0.kind == .openRouter }?.state == .future(AddTeammateCatalog.openRouterWhy), "release build: OpenRouter shows as Future")
        check(AddTeammateCatalog.openClawChoices(release)[1].state == .future(AddTeammateCatalog.remoteWhy), "release build: another computer shows as Future")
        check(rel.first { $0.kind == .openClaw }?.state == .onTeam(agent: "eve"), "release build with Eve set up: OpenClaw shows Eve on your team (nothing more to add here)")
        check(AddTeammateCatalog.tiles(releaseFresh).first { $0.kind == .openClaw }?.state == .add(.chooseOpenClaw, onTeam: []), "release build, fresh: OpenClaw still adds on this Mac")

        // Every tile and choice in every fixture: a button exactly when there's something to do.
        for (label, team) in [("first visit", firstVisit), ("your setup", yours), ("release", release), ("release fresh", releaseFresh)] {
            for tile in AddTeammateCatalog.tiles(team) {
                switch tile.state {
                case .future: check(tile.buttonTitle == nil, "\(label): \(tile.name) is Future with no button")
                case .onTeam(let agent): check(tile.buttonTitle == nil && team.names[agent] != nil, "\(label): \(tile.name) on your team links to a real page (\(agent))")
                case .add(let action, _):
                    let reachable = action != .chooseOpenClaw || AddTeammateCatalog.openClawChoices(team).contains { if case .add = $0.state { return true } else { return false } }
                    check(tile.buttonTitle != nil && reachable, "\(label): \(tile.name) button leads somewhere (\(action))")
                }
            }
        }

        // MARK: 2. OpenRouter setup status (pure)

        typealias S = OpenRouterSetupStatus
        check(S.lines(hasKey: false, modelChosen: false, checked: false).map(\.text) == ["Enter your key"], "status starts with Enter your key")
        check(S.lines(hasKey: false, modelChosen: false, checked: false).first?.who == .you, "Enter your key is your step")
        check(S.lines(hasKey: true, modelChosen: false, checked: false).map(\.text) == ["Choose a model"], "with a key: Choose a model")
        check(S.lines(hasKey: true, modelChosen: true, checked: false).map(\.text) == ["Check your key"], "with a model: Check your key")
        let after = S.lines(hasKey: true, modelChosen: true, checked: true)
        check(after.map(\.text) == ["Key checked", "Chat is on"] && after.map(\.who) == [.done, .done], "after Check: Key checked AND Chat is on (openrouter-citizens: chat is on)")
        check(after[1].note?.contains("no need to check again") == true, "the chat line tells you not to keep checking")
        check(![S.lines(hasKey: false, modelChosen: false, checked: false), S.lines(hasKey: true, modelChosen: true, checked: true)].joined().contains { $0.text.contains("is set up") }, "no \u{201C}OpenRouter is set up\u{201D} in the status")

        // MARK: 3. A synthetic library and a stubbed OpenRouter

        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("AddTeammate-" + UUID().uuidString)
        let library = base.appendingPathComponent("library", isDirectory: true)
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = base.appendingPathComponent("About You")
        defer { AgentBriefing.folderOverride = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AddRouterStub.self]
        var keys: [UUID: String] = [:]
        var writes = 0
        let client = OpenRouterClient(session: URLSession(configuration: config), read: { id in
            guard let key = keys[id] else { throw nativeFailure("No dummy key.") }; return key
        }, write: { writes += 1; keys[$0] = $1 })
        var connections = 0
        let env = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in connections += 1; return UnavailableRemoteTestTransport(agent: agent) },
                                      environment: env, workspaceSandbox: env, sqlite: true)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("synthetic library: " + (store.storageError ?? "")) }
        store.openRouter = client
        var project = Project(); project.name = "Fixture team"
        check(store.createProject(project, conversationTitle: "Collaboration", reconnect: false), "fixture project")
        check(store.save(), "fixture saved")

        // The page's team snapshot comes from the store.
        let team = AddTeammateTeam(store: store)
        check(team.grokCreated == store.preferences.grok.created && team.localOpenClawAdded == store.localOpenClawAdded, "snapshot reads Grok and this Mac's OpenClaw from the store")
        check(team.remoteAvailable && team.openRouterAvailable, "Staging fixture: another computer and OpenRouter available")
        check(team.names["claude"] != nil && team.names["codex"] != nil, "snapshot lists Claude and Codex as seats")
        check(AddTeammateCatalog.tiles(team).first { $0.kind == .grok }?.state == .add(.addGrok, onTeam: []), "fixture without Grok: Add Grok")
        // onboarding-picker-1: the page is setup's picker; Set up runs each provider's existing flow.
        check(AddTeammatePage.action(.claude, team: team) == .openPage("claude") && AddTeammatePage.action(.chatGPT, team: team) == .openPage("codex"), "picker: Claude and ChatGPT open their pages (sign-in lives there)")
        check(AddTeammatePage.action(.grok, team: team) == .addGrok && AddTeammatePage.action(.openRouter, team: team) == .addOpenRouter, "picker: Grok opens Grok setup; OpenRouter opens its key sheet")
        var noRouter = team; noRouter.openRouterAvailable = false
        check(AddTeammatePage.action(.openRouter, team: noRouter) == nil, "picker: OpenRouter can't be set up where the build doesn't offer it")
        check(AddTeammatePage.buttonTitle(.grok, state: .notFound) == "Set up Grok" && AddTeammatePage.buttonTitle(.claude, state: .reconnectNeeded([ProviderSeat(agent: "claude", name: "Steve")])) == "Open Steve's page", "picker: Set up <name>, or the teammate's page once they're on the list")
        check(AddTeammatePage.buttonTitle(.openRouter, state: .ready([ProviderSeat(agent: "openrouter-1", name: "Guide writer")])) == "Add another OpenRouter teammate", "picker: another OpenRouter teammate can be added")
        check(AddTeammatePage.openClawOnTeam(AddTeammateTeam(names: ["eve": "Eve", "hedy": "Hedy"], grokCreated: false, localOpenClawAdded: true, remoteOpenClaw: ["hedy"], openRouterSeats: [], remoteAvailable: true, openRouterAvailable: true)) == ["Eve", "Hedy"], "picker: the OpenClaw row names who is already on the team")
        var grokDone = AddTeammateTeam(store: store); grokDone.grokCreated = true
        check(AddTeammateCatalog.tiles(grokDone).first { $0.kind == .grok }?.state == .onTeam(agent: "grok"), "after Grok is set up: Grok on your team")

        func snapshot() -> [String: Data] {
            var out: [String: Data] = [:]
            for case let url as URL in files.enumerator(at: library, includingPropertiesForKeys: nil) ?? FileManager.DirectoryEnumerator() {
                if let data = try? Data(contentsOf: url) { out[url.path.replacingOccurrences(of: library.path, with: "")] = data }
            }
            return out
        }
        func pump(_ seconds: Double) async { try? await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }
        await pump(0.5)
        let rooms = store.conversations.count
        let disk = snapshot()

        // MARK: 4. OpenRouter states through the setup model

        AddRouterStub.reset()
        let model = OpenRouterSetupModel(store: store)
        check(model.status.map(\.text) == ["Enter your key"], "sheet opens on Enter your key")
        model.key = AddRouterStub.key
        check(model.status.map(\.text) == ["Choose a model"], "typing a key: Choose a model")
        check(AddRouterStub.captured.isEmpty, "typing a key contacts nobody")
        await model.browse()?.value
        check(model.selected == "example/writer" && model.status.map(\.text) == ["Check your key"], "after Browse: Check your key")
        check(AddRouterStub.chats == 0, "Browse never sends the Check sentence")
        await model.showKeyUsage()?.value
        check(AddRouterStub.chats == 0 && !model.checked, "Show key usage is not a Check")
        await model.check()?.value
        check(AddRouterStub.chats == 1, "Check sends exactly one test request, only when clicked")
        check(model.status.map(\.text) == ["Key checked", "Chat is on"], "after a successful Check: both lines (got \(model.status.map(\.text)))")
        check(!model.checkResult.isEmpty && model.problem.isEmpty, "Check result shown, no problem")
        model.selected = ""; model.selected = "example/writer"
        check(model.status.map(\.text) == ["Check your key"], "changing the model clears Key checked")
        AddRouterStub.status = 401
        await model.check()?.value
        check(model.status.map(\.text) == ["Check your key"] && model.problem.contains("rejected"), "a rejected Check stays on your step and says why")
        AddRouterStub.status = 200
        model.key = AddRouterStub.key + "x"
        check(model.status.map(\.text) == ["Choose a model"] && model.models.isEmpty, "a new key starts over at Choose a model")

        let existingSeat = OpenRouterSeat(name: "Fixture seat", job: "fixture job", model: "example/writer")
        let editing = OpenRouterSetupModel(store: store, existing: existingSeat)
        check(editing.status.map(\.text) == ["Check your key"], "editing a saved seat: key already saved, next is Check")

        // MARK: 5. Cancel saves nothing, contacts no provider, creates no room

        AddRouterStub.reset()
        let quiet = OpenRouterSetupModel(store: store)
        quiet.key = AddRouterStub.key; quiet.name = "Fixture writer"; quiet.job = "Writes fixture copy"
        quiet.cancel()
        check(quiet.cancelled && quiet.key.isEmpty, "Cancel drops the typed key")
        check(!quiet.save(), "after Cancel, save is refused")
        check(quiet.browse() == nil && quiet.check() == nil && quiet.showKeyUsage() == nil, "after Cancel, no call can start")
        await pump(0.3)
        check(AddRouterStub.captured.isEmpty, "Cancel before any call: no request reached the provider")

        // Cancel after Browse (the person looked at models) still saves nothing.
        AddRouterStub.reset()
        let browsed = OpenRouterSetupModel(store: store)
        browsed.key = AddRouterStub.key; browsed.name = "Fixture writer"; browsed.job = "Writes fixture copy"
        await browsed.browse()?.value
        check(browsed.canSave, "before Cancel the sheet could save")
        let seen = AddRouterStub.captured.count
        browsed.cancel()
        await pump(0.3)
        check(AddRouterStub.captured.count == seen && AddRouterStub.chats == 0, "Cancel after Browse sends nothing more and never the Check")

        // Cancel while a call is in flight: the call is stopped and its answer kept nowhere.
        AddRouterStub.reset(); AddRouterStub.hold = true
        let held = OpenRouterSetupModel(store: store)
        held.key = AddRouterStub.key
        let pending = held.browse()
        await pump(0.4)
        check(AddRouterStub.captured == ["/api/v1/models/user"], "the held Browse reached the stub")
        held.cancel()
        await pending?.value
        await pump(0.3)
        check(AddRouterStub.stopped >= 1, "Cancel stopped the request in flight")
        check(held.models.isEmpty && held.problem.isEmpty && !held.loading, "the stopped call left nothing behind")
        AddRouterStub.hold = false

        check(writes == 0 && keys.isEmpty, "Cancel: no key written to the key store")
        check((store.preferences.openRouterSeats ?? []).isEmpty, "Cancel: no OpenRouter teammate saved")
        check(store.conversations.count == rooms && !store.conversations.contains { OpenRouterSeat.owns($0.focusedAgent) }, "Cancel: no room created")
        await pump(0.5)
        let diskAfter = snapshot()
        let changed = Set(disk.keys).union(diskAfter.keys).filter { disk[$0] != diskAfter[$0] }.sorted()
        check(changed.isEmpty, "Cancel: the library on disk is unchanged (changed: \(changed))")
        check(connections == 0, "no teammate transport was opened")

        // The view's Cancel button runs the model's Cancel, then closes the sheet.
        if let checkout = ProcessInfo.processInfo.environment["SILKWIRE_SOURCE_CHECKOUT"] {
            let source = try String(contentsOf: URL(fileURLWithPath: checkout).appendingPathComponent("Sources/Silkwire/OpenRouterViews.swift"), encoding: .utf8)
            check(source.contains(#"Button("Cancel") { model.cancel(); done() }"#), "the sheet's Cancel button calls model.cancel() before closing")
            check(source.contains("Check sends a fixed test sentence and may cost a fraction of a cent.") && !source.contains("Room sending stays off."), "the fraction-of-a-cent line is kept; \"Room sending stays off\" is gone (openrouter-chat-1)")
            check(source.contains(#"Button("Check") { model.check() }"#), "Check stays its own button")
            let connections = try String(contentsOf: URL(fileURLWithPath: checkout).appendingPathComponent("Sources/Silkwire/ConnectionsView.swift"), encoding: .utf8)
            check(!connections.contains("Add teammate…") && !connections.contains("addMenu") && connections.contains(#"Button("Add a teammate")"#), "Teammates: the old two-item menu is gone; Add a teammate opens the page")
        } else { check(false, "SILKWIRE_SOURCE_CHECKOUT is set (sealed runs set it)") }

        // Positive control: the same spies see a real save (dummy key into the fixture store).
        AddRouterStub.reset()
        let saving = OpenRouterSetupModel(store: store)
        saving.key = AddRouterStub.key; saving.name = "Fixture writer"; saving.job = "Writes fixture copy"
        await saving.browse()?.value
        check(saving.save(), "control: Start one-on-one saves")
        check(writes == 1 && (store.preferences.openRouterSeats ?? []).count == 1 && store.conversations.count == rooms + 1, "control: the spies see the key, the seat and the new room")
        check(AddRouterStub.chats == 0, "control: saving sends no chat")

        print("AddTeammateTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
