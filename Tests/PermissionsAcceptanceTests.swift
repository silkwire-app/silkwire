import Foundation

// Acceptance for Settings > Permissions and Add a teammate.
// Disposable library only. No real accounts, no Keychain, no live providers.
// File access in one room is not membership. Turning it off for one teammate in one
// room must leave that teammate in both rooms, leave their other permissions alone,
// and after a reopen deny the sample file only in that room.
//
// NOT BUILT YET: per-room file access (Jason's decision for this build). The checks that need a
// per-room file-access switch are recorded with notBuilt(...) below, not counted as failures and
// not deleted. The granted-folder read checks at the end do not need that switch and still count.

@MainActor private final class AcceptanceDriver: ComputerDriving {
    var backendName: String { "acceptance fixture" }
    var lastSyntheticEvent: Date { .distantPast }
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: nil, bundleID: nil, windowTitle: nil) }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("acceptance fixture does not capture the screen") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { throw nativeFailure("acceptance fixture does not drive the Mac") }
}

@MainActor private final class AcceptanceTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    var response: (String, Int) -> String = { _, _ in "Fixture response" }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false)
        self.identity = value
        return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        eventHandler?(.delta(response(text, prompts.count)))
        eventHandler?(.finished(status: "completed", message: nil))
        await Task.yield()
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {
        ConnectionDetail(agent: "claude", installed: true, signedIn: true, account: "Synthetic", model: "fixture", effort: "low", speed: "included", permissions: "read", usage: [], models: [], note: nil)
    }
}

@main struct PermissionsAcceptanceTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0, notBuiltChecks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        // A check that needs a per-room file-access switch, which this build does not have.
        // Reason: "not built yet: per-room file access" (Jason). Printed with what it saw, never a pass or a failure.
        let notBuiltReason = "not built yet: per-room file access"
        func notBuilt(_ value: Bool, _ label: String) {
            notBuiltChecks += 1
            print("NOT BUILT YET (\(notBuiltReason)): " + label + " [would be \(value ? "PASS" : "FAIL")]")
        }
        func wait(_ events: () -> [[String: Any]], _ request: String) async -> Bool {
            for _ in 0..<400 {
                if events().contains(where: { $0["type"] as? String == "settled" && $0["requestId"] as? String == request }) { return true }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }

        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("PermissionsAcceptance-" + UUID().uuidString)
        let library = base.appendingPathComponent("library", isDirectory: true)
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = base.appendingPathComponent("About You")
        defer { AgentBriefing.folderOverride = nil }

        let sample = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("silkwire-accept-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: sample, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: sample) }
        let token = "SAMPLE-TOKEN-441"
        try (token + "\n").write(to: sample.appendingPathComponent("sample.txt"), atomically: true, encoding: .utf8)
        let folders: [[String: String]] = [["id": "notes", "name": "Sample notes", "root": sample.path]]

        // MARK: Permission choices, written, then read back as a reopen

        let computerRoot = library.appendingPathComponent("Computer Control", isDirectory: true)
        let firstCenter = ComputerControlCenter.open(library: computerRoot, driver: AcceptanceDriver(), live: false)
        firstCenter.update {
            $0.enabledAgents["claude"] = false
            $0.enabledAgents["eve"] = false
            $0.enabledAgents["codex"] = true
            $0.idleSeconds = 45
        }
        check(firstCenter.notice == nil, "computer settings saved (notice: \(firstCenter.notice ?? "none"))")

        let env = WorkspaceEnvironment(staging: true, library: library)
        var keys: [UUID: String] = [:]
        var writes = 0
        var projectID = UUID()
        var computerFile = Data()
        do {
        let store = ConversationStore(directory: library, transportFactory: { _, _ in UnavailableRemoteTestTransport(agent: "fixture") },
                                      environment: env, workspaceSandbox: env, sqlite: false)
        guard store.storageError == nil, let web = store.webAccess else { throw nativeFailure("synthetic library: " + (store.storageError ?? "no web access")) }
        store.openRouter = OpenRouterClient(session: URLSession(configuration: .ephemeral), read: { id in
            guard let key = keys[id] else { throw nativeFailure("No dummy key.") }
            return key
        }, write: { writes += 1; keys[$0] = $1 })

        check(web.requestLevel(.allowed, agent: "claude", name: "Claude") == false && web.pendingWiden?.agent == "claude", "widening Claude to Allowed sites asks first")
        web.confirmWiden()
        check(web.level(for: "claude") == .allowed && web.pendingWiden == nil, "Allow applies Allowed sites for Claude")
        check(web.requestLevel(.publicWeb, agent: "eve", name: "Eve") == false, "widening Eve asks first")
        web.confirmWiden()
        check(web.requestLevel(.off, agent: "eve", name: "Eve"), "narrowing Eve to Off applies at once")
        check(web.level(for: "eve") == .off, "Eve is Off after narrowing")
        check(web.requestLevel(.publicWeb, agent: "codex", name: "Codex") == false, "widening Codex asks first")
        web.cancelWiden()
        check(web.level(for: "codex") == .off && web.pendingWiden == nil, "cancelling the widen leaves Codex Off")
        web.addSite("example.test")
        check(web.sites == ["example.test"], "allowed site list saved")

        // MARK: One teammate, two rooms, file access off in one room only

        var project = Project()
        project.name = "Fixture project"
        check(store.createProject(project, conversationTitle: "Room On", reconnect: false), "fixture project and Room On")
        let onID = store.conversation.id
        projectID = store.conversation.projectID!
        check(store.updateConversation(onID) { $0.roomMembers = ["eve", "claude", "codex"] } && store.save(), "Room On lists Eve, Claude and Codex")
        check(store.newConversation(title: "Room Off", reconnect: false), "Room Off, without connecting")
        let offID = store.conversation.id
        check(store.updateConversation(offID) { $0.roomMembers = ["eve", "claude", "codex"] } && store.save(), "Room Off lists Eve, Claude and Codex")
        let webBefore = (store.webAccess?.level(for: "claude"), store.webAccess?.level(for: "eve"), store.webAccess?.level(for: "codex"), store.webAccess?.sites ?? [])
        let computerBefore = try Data(contentsOf: computerRoot.appendingPathComponent("settings.json"))
        // The only saved control that stops a teammate reading this room's files removes them from the room.
        do { try store.setLocalRoomMember("claude", included: false) }
        catch { check(false, "turn off Claude's file access in Room Off: \(error.localizedDescription)") }
        let offNow = store.savedConversation(offID)
        let onNow = store.savedConversation(onID)
        notBuilt(offNow?.roomMembers?.contains("claude") == true && offNow?.removedRoomMembers?.contains("claude") != true,
              "turning off file access leaves Claude in that room (members \(offNow?.roomMembers ?? []), removed \(offNow?.removedRoomMembers ?? []))")
        check(onNow?.roomMembers == ["eve", "claude", "codex"], "Claude is still in the room where file access stays on, with the same teammates")
        check(store.webAccess?.level(for: "claude") == webBefore.0 && store.webAccess?.level(for: "eve") == webBefore.1 && store.webAccess?.level(for: "codex") == webBefore.2 && store.webAccess?.sites == webBefore.3,
              "web permissions are unchanged by turning off file access in one room")
        check(try Data(contentsOf: computerRoot.appendingPathComponent("settings.json")) == computerBefore, "computer permissions are unchanged by turning off file access in one room")

        func fingerprint(_ store: ConversationStore) -> String {
            let rooms = store.conversations.map { "\($0.id.uuidString)|\($0.title)|\($0.roomMembers?.joined(separator: ",") ?? "whole")|\($0.removedRoomMembers?.joined(separator: ",") ?? "")" }.sorted().joined(separator: "\n")
            let levels = (store.preferences.agentWebLevels ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            let seats = (store.preferences.openRouterSeats ?? []).map(\.name).sorted().joined(separator: ",")
            return rooms + "\n" + levels + "\n" + (store.webAccess?.sites.joined(separator: ",") ?? "") + "\n" + seats
                + "\ngrok=\(store.preferences.grok.created) local=\(store.localOpenClawAdded) count=\(store.conversations.count)"
        }
        func roomList(_ store: ConversationStore) -> String {
            store.conversations.map {
                "\($0.id.uuidString)|\($0.title)|\($0.roomMembers?.joined(separator: ",") ?? "whole")|\($0.removedRoomMembers?.joined(separator: ",") ?? "")"
            }.sorted().joined(separator: "\n")
        }
        let beforeCancel = fingerprint(store)
        let roomsBefore = store.conversations.count
        let priorRooms = roomList(store)
        let beforeWrites = writes
        let sitesBefore = store.webAccess?.sites ?? []
        let grokBefore = store.preferences.grok.created
        let localBefore = store.localOpenClawAdded

        // MARK: Cancel at each Add a teammate step

        let team = AddTeammateTeam(store: store)
        _ = AddTeammateCatalog.tiles(team)
        _ = AddTeammateCatalog.openClawChoices(team)
        check(fingerprint(store) == beforeCancel && writes == beforeWrites, "standing on the tile page, and opening the OpenClaw choices, changes nothing")

        let typed = OpenRouterSetupModel(store: store)
        typed.key = "sk-or-v1-acceptance-dummy"
        typed.name = "Fixture writer"
        typed.job = "Writes fixture copy"
        typed.selected = "example/writer"
        check(typed.status.map(\.text) == ["Check your key"], "with a key and a model the sheet is on Check your key")
        typed.cancel()
        check(typed.cancelled && typed.key.isEmpty && !typed.save() && typed.browse() == nil && typed.check() == nil, "Cancel drops the key and refuses save and later calls")

        let untouched = OpenRouterSetupModel(store: store)
        untouched.cancel()
        check(!untouched.save(), "Cancel on the opening step (Enter your key) refuses save")
        check(fingerprint(store) == beforeCancel && writes == beforeWrites && keys.isEmpty, "Cancel at each step adds nobody and changes nothing")

        // MARK: Adding a teammate leaves everyone already here unchanged

        let saving = OpenRouterSetupModel(store: store)
        saving.key = "sk-or-v1-acceptance-dummy"
        saving.name = "Fixture writer"
        saving.job = "Writes fixture copy"
        saving.selected = "example/writer"
        check(saving.save() && writes == 1 && (store.preferences.openRouterSeats ?? []).count == 1, "adding the fixture teammate saves that one seat")
        check(store.conversations.contains { OpenRouterSeat.owns($0.focusedAgent) } && store.conversations.count == roomsBefore + 1, "the new teammate has one new room")
        let keptRooms = store.conversations.filter { !OpenRouterSeat.owns($0.focusedAgent) }.map {
            "\($0.id.uuidString)|\($0.title)|\($0.roomMembers?.joined(separator: ",") ?? "whole")|\($0.removedRoomMembers?.joined(separator: ",") ?? "")"
        }.sorted().joined(separator: "\n")
        check(keptRooms == priorRooms, "existing rooms and their members are unchanged")
        check(store.webAccess?.level(for: "claude") == .allowed && store.webAccess?.level(for: "eve") == .off && store.webAccess?.level(for: "codex") == .off,
              "existing web levels are unchanged by the add")
        check(store.webAccess?.sites == sitesBefore && store.preferences.grok.created == grokBefore && store.localOpenClawAdded == localBefore,
              "allowed sites, Grok and this Mac's OpenClaw are unchanged (sites \(store.webAccess?.sites ?? []) / \(sitesBefore), grok \(store.preferences.grok.created), local \(store.localOpenClawAdded))")
        computerFile = try Data(contentsOf: computerRoot.appendingPathComponent("settings.json"))
        store.shutdown()
        }

        // MARK: Reopen

        let again = ConversationStore(directory: library, transportFactory: { _, _ in UnavailableRemoteTestTransport(agent: "fixture") },
                                      environment: env, workspaceSandbox: env, sqlite: false)
        defer { again.shutdown() }
        guard again.storageError == nil, let webAgain = again.webAccess else { throw nativeFailure("reopen: " + (again.storageError ?? "no web access")) }
        check(webAgain.level(for: "claude") == .allowed && webAgain.level(for: "eve") == .off && webAgain.level(for: "codex") == .off && webAgain.sites == ["example.test"],
              "web choices are unchanged after reopening")
        check((again.preferences.openRouterSeats ?? []).map(\.name) == ["Fixture writer"], "the added teammate is still there after reopening")
        let reopenedCenter = ComputerControlCenter.open(library: computerRoot, driver: AcceptanceDriver(), live: false)
        check(!reopenedCenter.isEnabled(for: "claude") && !reopenedCenter.isEnabled(for: "eve") && reopenedCenter.isEnabled(for: "codex") && reopenedCenter.settings.idleSeconds == 45,
              "computer switches and the idle wait are unchanged after reopening")
        check(try Data(contentsOf: computerRoot.appendingPathComponent("settings.json")) == computerFile, "reopening did not rewrite computer settings")

        guard let onRoom = again.conversations.first(where: { $0.title == "Room On" }),
              let offRoom = again.conversations.first(where: { $0.title == "Room Off" }),
              let projectAgain = again.projects.first(where: { $0.id == projectID }) else { throw nativeFailure("reopened rooms missing") }
        let onTeam = again.participants(in: onRoom, project: projectAgain)
        let offTeam = again.participants(in: offRoom, project: projectAgain)
        check(onTeam.contains("claude") && onTeam.contains("eve") && onTeam.contains("codex"), "after reopen, Room On still includes Claude (got \(onTeam))")
        notBuilt(offTeam.contains("claude") && offTeam.contains("eve") && offTeam.contains("codex"), "after reopen, Room Off still includes Claude (got \(offTeam))")

        // MARK: The sample file, after reopen. Claude stays in both rooms.

        @MainActor final class AcceptanceSink {
            var transports: [String: AcceptanceTransport] = [:]
            var events: [[String: Any]] = []
            func make() -> NativeRoom {
                NativeRoom(emit: { [weak self] event in self?.events.append(event) }, factory: { [weak self] agent, _ in
                    let transport = AcceptanceTransport()
                    self?.transports[agent] = transport
                    return transport
                })
            }
        }

        let offSink = AcceptanceSink()
        let offLive = offSink.make()
        await offLive.dispatch(["action": "connect", "conversationID": offRoom.id.uuidString, "participants": offTeam, "projectFolders": folders])
        let claudeStillThere = offTeam.contains("claude") && offSink.transports["claude"] != nil
        offSink.transports["claude"]?.response = { _, count in
            count == 1 ? "<<READ_PROJECT {\"action\":\"read\",\"folderId\":\"notes\",\"path\":\"sample.txt\"}>>" : "Claude finished"
        }
        let claudeOffRead = UUID().uuidString
        var claudeOffSettled = false
        if claudeStillThere {
            await offLive.dispatch(["action": "send", "requestId": claudeOffRead, "text": "Read the sample file", "targets": ["claude"], "history": [], "attachments": []])
            claudeOffSettled = await wait({ offSink.events }, claudeOffRead)
        }
        let claudeSawFile = offSink.transports["claude"]?.prompts.last?.contains(token) == true
        notBuilt(claudeStillThere && claudeOffSettled && !claudeSawFile,
              "after reopen, the sample file is denied to Claude in that room while Claude is still in it (connected \(claudeStillThere), saw file \(claudeSawFile))")
        offSink.transports["eve"]?.response = { _, count in
            count == 1 ? "<<READ_PROJECT {\"action\":\"read\",\"folderId\":\"notes\",\"path\":\"sample.txt\"}>>" : "Eve read it"
        }
        let eveRead = UUID().uuidString
        await offLive.dispatch(["action": "send", "requestId": eveRead, "text": "Read the sample file", "targets": ["eve"], "history": [], "attachments": []])
        // Granted-folder read: a teammate in a room reads a known sample from a granted folder.
        // This does not need per-room file access and is a real check in this build.
        check(await wait({ offSink.events }, eveRead), "Eve's read in Room Off settled")
        check(offSink.transports["eve"]?.prompts.last?.contains(token) == true, "someone still in Room Off can read the sample file")
        offLive.close()

        let onSink = AcceptanceSink()
        let onLive = onSink.make()
        await onLive.dispatch(["action": "connect", "conversationID": onRoom.id.uuidString, "participants": onTeam, "projectFolders": folders])
        check(onSink.transports["claude"] != nil, "Room On connects Claude")
        onSink.transports["claude"]?.response = { _, count in
            count == 1 ? "<<READ_PROJECT {\"action\":\"read\",\"folderId\":\"notes\",\"path\":\"sample.txt\"}>>" : "Claude read it"
        }
        let claudeRead = UUID().uuidString
        await onLive.dispatch(["action": "send", "requestId": claudeRead, "text": "Read the sample file", "targets": ["claude"], "history": [], "attachments": []])
        check(await wait({ onSink.events }, claudeRead), "Claude's read in Room On settled")
        check(onSink.transports["claude"]?.prompts.last?.contains(token) == true, "Claude can still read the sample file in the room where access stayed on")
        onLive.close()

        print("PermissionsAcceptanceTests: \(checks) checks, \(failures) failures, \(notBuiltChecks) not built yet (\(notBuiltReason))")
        if failures > 0 { exit(1) }
    }
}
