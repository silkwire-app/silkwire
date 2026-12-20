import AppKit
import Darwin
import Foundation

// Beta safe defaults, round 2 (Jason, Nov 29). Run inside logs/scripts/run-check.sh (private HOME,
// clean environment, isolation sandbox). Written against calls that already existed at 91385bd, so
// the same file runs before the fix (where each section fails) and after it (where all pass).
//   0. Isolation first: no real key, sign-in, SSH agent or outside network is reachable.
//   1. A Computer Control folder whose settings file is missing or unreadable is everything off,
//      across restarts: interrupted first launches (folder, no file; a half-written file), a file
//      that isn't valid settings, and one that can't be opened. An unreadable file is never deleted.
//   2. In an existing library, a teammate added later starts off; existing switches stay as they were.
//   3. Web inspection: a new library has it off with no preset sites (an interrupted first launch
//      too); an existing library keeps the sites it had, across restarts.
//   4. A fresh library approves no folder for deleting without asking; existing approvals stay.
// Synthetic libraries, a synthetic screen and scripted teammates only.

fileprivate func socketsNow() -> Int {
    let pid = getpid()
    let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { return -1 }
    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 16)
    let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.stride))
    guard used > 0 else { return -1 }
    var internet = 0
    for fd in fds.prefix(Int(used) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
        var info = socket_fdinfo()
        guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.stride)) > 0 else { continue }
        if info.psi.soi_family == AF_INET || info.psi.soi_family == AF_INET6 { internet += 1 }
    }
    return internet
}

/// A scripted teammate that records each capability snapshot (its briefing) it is sent.
@MainActor final class Round2Transport: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var briefings: [String] = []
    var replies: [String] = []
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        briefings.append(capabilities)
        let value = saved ?? ProviderIdentity(id: "synthetic-\(agent)-" + UUID().uuidString, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        briefings.append(capabilities)
        let reply = replies.isEmpty ? "Done." : replies.removeFirst()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(5))
            self?.eventHandler?(.delta(reply)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic teammate") }
}

/// A synthetic screen: records requests; touches no real pointer, keyboard or screen.
@MainActor final class Round2Screen: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    var performed: [String] = []
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Untitled") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { performed.append("screenshot"); throw nativeFailure("synthetic screen") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { performed.append(request.action.rawValue); return [:] }
}

@main struct BetaSafeDefaults2Tests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        var failedSections = Set<String>()
        var section = ""
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; failedSections.insert(section); print("FAIL: " + label) }
        }
        let files = FileManager.default
        let environment = ProcessInfo.processInfo.environment

        // MARK: 0. Isolation first
        do {
            var problems: [String] = []
            let real = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? ""
            if real.isEmpty { problems.append("the account's home folder could not be looked up") }
            if NSHomeDirectory() == real { problems.append("HOME is the real home") }
            for name in ["SSH_AUTH_SOCK", "GH_TOKEN", "GITHUB_TOKEN"] where environment[name] != nil { problems.append(name + " is set") }
            // Folders only: listing is refused by the sandbox; no key or credential file is opened.
            for folder in [".ssh", ".config/gh", "Library/Keychains", ".openclaw/workspace/secrets"] where !real.isEmpty {
                if (try? files.contentsOfDirectory(atPath: real + "/" + folder)) != nil { problems.append(real + "/" + folder + " is readable") }
            }
            let probe = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_port = in_port_t(443).bigEndian
            inet_pton(AF_INET, "192.0.2.1", &address.sin_addr)
            _ = fcntl(probe, F_SETFL, O_NONBLOCK)
            let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            let error = errno; close(probe)
            if !(connected == -1 && error == EPERM) { problems.append("an outside connection was not refused (connect \(connected), errno \(error))") }
            if problems.isEmpty { print("ISOLATION OK: private HOME, no SSH agent or token, real key folders unreadable, outside network refused") }
            else { print("ISOLATION FAILED, no test runs: " + problems.joined(separator: "; ")); exit(2) }
        }

        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        func wait(_ seconds: Double = 20, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
            return condition()
        }
        // Inside this test's synthetic root (TestIsolation refuses the system temp folder; beta job 1, test 9).
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("BetaSafeDefaults2-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base); AgentBriefing.folderOverride = nil; SetupModel.folderOverride = nil; UserIdentity.invalidate() }
        AgentBriefing.usePreferencesBackstop = false
        let home = NSHomeDirectory()
        let team = ["eve", "claude", "codex"]

        func open(_ folder: URL) -> ComputerControlCenter { ComputerControlCenter.open(library: folder, driver: Round2Screen(), live: false, initialIdle: 3600) }
        func folder(_ label: String) -> URL { base.appendingPathComponent(label, isDirectory: true).appendingPathComponent("Computer Control", isDirectory: true) }
        func settingsFile(_ folder: URL) -> URL { folder.appendingPathComponent("settings.json") }
        /// What a first launch leaves if it stops after the center made its folders, before any save.
        func interruptedFolder(_ label: String) throws -> URL {
            let value = folder(label)
            try files.createDirectory(at: value.appendingPathComponent("Audit/Screens"), withIntermediateDirectories: true)
            return value
        }
        func allOff(_ center: ComputerControlCenter, extra: [String] = []) -> Bool {
            (team + ["grok", "later-teammate"] + extra).allSatisfy { !center.isEnabled(for: $0) && center.capabilities(for: $0, conversationID: "x").isEmpty }
                && !center.connectionConnected(AskFirstPolicy.github) && !center.connectionConnected(AskFirstPolicy.server) && center.settings.projectFolders.isEmpty
        }
        func state(_ center: ComputerControlCenter) -> String {
            "on: \((team + ["grok", "later-teammate"]).filter { center.isEnabled(for: $0) }), github \(center.connectionConnected(AskFirstPolicy.github)), server \(center.connectionConnected(AskFirstPolicy.server)), folders \(center.settings.projectFolders)"
        }
        /// Asks for a harmless local command as Claude; returns whether it ran (a tripwire file appears).
        let scratch = base.appendingPathComponent("scratch", isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: true)
        func ran(_ center: ComputerControlCenter, _ name: String) async -> (ran: Bool, sockets: Int) {
            let tripwire = scratch.appendingPathComponent("tripwire-" + name); try? files.removeItem(at: tripwire)
            let before = socketsNow()
            let request = try! ComputerRequest.validate(["action": "shell", "command": "touch '\(tripwire.path)'", "cwd": scratch.path])
            _ = await center.perform(request, agent: "claude", conversationID: "round-2", projectRoots: [scratch.path]) { _ in }
            return (files.fileExists(atPath: tripwire.path), socketsNow() - before)
        }
        // The settings file exactly as 237403a wrote it: sorted keys, no round-1 or round-2 fields.
        struct LegacySettings: Codable { var enabledAgents: [String: Bool]; var rules: [AskFirstRule]; var idleSeconds: Double; var projectFolders: [String]; var disabledConnections: [String] }
        let legacyEncoder = JSONEncoder(); legacyEncoder.outputFormatting = [.sortedKeys]
        let legacyAllOn = LegacySettings(enabledAgents: ["eve": true, "claude": true, "codex": true], rules: AskFirstPolicy.defaultRules, idleSeconds: 20, projectFolders: ["~/Projects"], disabledConnections: [])

        // MARK: 1. Missing or unreadable settings: everything off, across restarts
        section = "1 missing/unreadable"
        do {
            // Interrupted first launch: the folder was made, the settings were never saved.
            let interrupted = try interruptedFolder("interrupted-no-file")
            let first = open(interrupted)
            check(allOff(first), "interrupted first launch (folder, no settings file): everything off (\(state(first)))")
            let firstRun = await ran(first, "interrupted")
            check(!firstRun.ran && firstRun.sockets == 0, "interrupted first launch: Claude's local command is refused, nothing ran, no connection (ran \(firstRun.ran), sockets \(firstRun.sockets))")
            let restarted = open(interrupted)
            check(allOff(restarted), "interrupted first launch, after a restart: still everything off (\(state(restarted)))")

            // Interrupted first launch: a settings file cut off part-way.
            let fresh = try legacyEncoder.encode(ComputerAccessSettings.freshInstall)
            let halfFolder = try interruptedFolder("interrupted-half-file")
            let half = fresh.prefix(fresh.count / 2)
            try half.write(to: settingsFile(halfFolder))
            let halfOpen = open(halfFolder)
            check(allOff(halfOpen), "half-written settings file: everything off (\(state(halfOpen)))")
            check(halfOpen.notice?.localizedCaseInsensitiveContains("could not be read") == true && halfOpen.notice?.localizedCaseInsensitiveContains("off") == true,
                  "half-written settings file: the notice says it couldn't be read and everything is off (\(halfOpen.notice ?? "no notice"))")
            let halfAgain = open(halfFolder)
            check(allOff(halfAgain), "half-written settings file, after a restart: still everything off (\(state(halfAgain)))")
            check((try? Data(contentsOf: settingsFile(halfFolder))) == half, "half-written settings file: left exactly as it was (never deleted or rewritten on open)")
            // The person's first change sets the unreadable file aside and saves a valid one.
            halfAgain.update { $0.enabledAgents["claude"] = true }
            check(halfAgain.notice == nil, "first change: the could-not-be-read notice clears once a valid file is saved (\(halfAgain.notice ?? "none"))")
            let asides = ((try? files.contentsOfDirectory(atPath: halfFolder.path)) ?? []).filter { $0.hasPrefix("settings.unreadable-") }
            let kept = asides.first.flatMap { try? Data(contentsOf: halfFolder.appendingPathComponent($0)) }
            let afterChange = open(halfFolder)
            check(asides.count == 1 && kept == half, "first change: the unreadable file is set aside unchanged (\(asides))")
            check(afterChange.isEnabled(for: "claude") && !afterChange.isEnabled(for: "codex") && !afterChange.isEnabled(for: "eve") && afterChange.notice == nil,
                  "first change: saved; after a restart only Claude is on (\(state(afterChange)))")

            // Readable JSON that isn't a saved choice.
            for (label, text) in [("empty-object", "{}"), ("wrong-type", #"{"enabledAgents":"yes","idleSeconds":20}"#), ("not-an-object", "[true]"), ("empty-file", "")] {
                let value = try interruptedFolder("invalid-" + label)
                try Data(text.utf8).write(to: settingsFile(value))
                let center = open(value)
                check(allOff(center), "settings file \(label): everything off (\(state(center)))")
                check(allOff(open(value)), "settings file \(label), after a restart: still everything off")
            }

            // A settings file that can't be opened at all.
            let lockedFolder = try interruptedFolder("unreadable-permissions")
            try legacyEncoder.encode(legacyAllOn).write(to: settingsFile(lockedFolder))
            try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: settingsFile(lockedFolder).path)
            let locked = open(lockedFolder)
            let lockedAgain = open(lockedFolder)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsFile(lockedFolder).path)
            check(allOff(locked) && allOff(lockedAgain), "settings file that can't be opened: everything off, before and after a restart (\(state(locked)))")
            check((try? Data(contentsOf: settingsFile(lockedFolder))) == (try legacyEncoder.encode(legacyAllOn)), "settings file that can't be opened: left exactly as it was")

            // A valid saved choice is still kept.
            let valid = try interruptedFolder("valid-saved")
            try legacyEncoder.encode(legacyAllOn).write(to: settingsFile(valid))
            let validOpen = open(valid)
            check(team.allSatisfy { validOpen.isEnabled(for: $0) } && validOpen.connectionConnected(AskFirstPolicy.github), "a valid saved file keeps its switches (\(state(validOpen)))")
        }

        // MARK: 2. Existing libraries: a teammate added later starts off
        section = "2 later teammate"
        do {
            // `agents` at open is this library's team (Eve, Claude, Codex; Grok isn't set up here).
            for (label, legacy) in [("all-on", legacyAllOn),
                                    ("mixed", LegacySettings(enabledAgents: ["eve": true, "claude": true, "codex": false], rules: AskFirstPolicy.defaultRules, idleSeconds: 45, projectFolders: ["~/Projects", "~/Work"], disabledConnections: ["github"]))] {
                let value = try interruptedFolder("existing-" + label)
                try legacyEncoder.encode(legacy).write(to: settingsFile(value))
                let center = open(value)
                for agent in team { check(center.isEnabled(for: agent) == legacy.enabledAgents[agent], "existing \(label): \(agent) keeps its switch (\(legacy.enabledAgents[agent] == true ? "on" : "off"))") }
                for added in ["grok", "later-teammate", "remote-hedy"] { check(!center.isEnabled(for: added), "existing \(label): \(added), added later, starts off") }
                let restarted = open(value)
                check(team.allSatisfy { restarted.isEnabled(for: $0) == legacy.enabledAgents[$0] } && !restarted.isEnabled(for: "grok") && !restarted.isEnabled(for: "later-teammate"),
                      "existing \(label), after a restart: same switches, later teammates still off (\(state(restarted)))")
                check(center.settings.idleSeconds == legacy.idleSeconds && center.settings.projectFolders == legacy.projectFolders && center.connectionConnected(AskFirstPolicy.github) == !legacy.disabledConnections.contains("github"),
                      "existing \(label): idle wait, folders and GitHub unchanged")
            }
        }

        // MARK: 3. Web inspection
        section = "3 web inspection"
        do {
            var transports: [String: Round2Transport] = [:]
            var pending: [String] = []
            func library(_ label: String, legacyPreferences: Bool, sitesValue: Any? = nil) throws -> URL {
                let root = base.appendingPathComponent("web-" + label, isDirectory: true)
                try files.createDirectory(at: root, withIntermediateDirectories: true)
                AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
                SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
                UserIdentity.invalidate(); SetupModel.shared.reload()
                var project = Project(); project.name = "Synthetic " + label; project.participants = ["claude"]; project.autoPlaceholder = false
                var room = Conversation(); room.projectID = project.id; room.recipient = "claude"; room.roomMembers = ["claude"]
                var preferences = WorkspacePreferences(); preferences.localOpenClawDisplayName = "Eve"
                var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)
                workspace.environment = "staging"
                var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(workspace)) as! [String: Any]
                if legacyPreferences {   // As 237403a saved it: preferences without the round-2 field.
                    var saved = json["preferences"] as! [String: Any]; saved.removeValue(forKey: "webInspectionSites"); json["preferences"] = saved
                }
                if let sitesValue { var saved = json["preferences"] as! [String: Any]; saved["webInspectionSites"] = sitesValue; json["preferences"] = saved }
                try JSONSerialization.data(withJSONObject: json).write(to: root.appendingPathComponent("workspace.json"))
                return root
            }
            func store(_ root: URL) async -> ConversationStore {
                transports = [:]
                let env = WorkspaceEnvironment(staging: true, library: root)
                let center = ComputerControlCenter.open(library: root.appendingPathComponent("Computer Control"), driver: Round2Screen(), live: false, initialIdle: 3600)
                let value = ConversationStore(directory: root, transportFactory: { agent, _ in let t = Round2Transport(agent); t.replies = pending; transports[agent] = t; return t },
                                              environment: env, workspaceSandbox: env, computer: center, sqlite: false)
                await value.start()
                return value
            }
            func turn(_ store: ConversationStore, _ reply: String = "Done.") async -> String {
                // Claude connects first (its connect briefing), then the message is sent.
                _ = await wait(20) { (transports["claude"]?.briefings.count ?? 0) > 0 && !store.busy }
                pending = [reply]; transports["claude"]?.replies = [reply]
                store.conversation.recipient = "claude"; store.conversation.draft = "Please look at the site."
                for _ in 0..<40 where !store.conversation.draft.isEmpty { store.send(); try? await Task.sleep(for: .milliseconds(250)) }
                _ = await wait(40) { !store.busy && (transports["claude"]?.briefings.count ?? 0) >= 2 }
                _ = await wait(40) { !store.busy }
                print("turn: sent \(store.conversation.draft.isEmpty); \(transports["claude"]?.briefings.count ?? 0) briefings; room authors \(store.conversation.messages.map(\.author))")
                return transports["claude"]?.briefings.joined(separator: "\n---\n") ?? ""
            }
            func savedSites(_ root: URL) -> [String]? {
                guard let data = try? Data(contentsOf: root.appendingPathComponent("workspace.json")),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let preferences = json["preferences"] as? [String: Any] else { return nil }
                return preferences["webInspectionSites"] as? [String]
            }
            func inspections(_ root: URL) -> [String] {
                (files.enumerator(atPath: root.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix("Web Inspections") }
            }

            // A brand-new library, opened over what an interrupted first launch left behind.
            let newRoot = base.appendingPathComponent("web-brand-new", isDirectory: true)
            try files.createDirectory(at: newRoot.appendingPathComponent("Computer Control/Audit/Screens"), withIntermediateDirectories: true)
            AgentBriefing.folderOverride = newRoot.appendingPathComponent("About You", isDirectory: true)
            SetupModel.folderOverride = newRoot.appendingPathComponent("Setup", isDirectory: true)
            UserIdentity.invalidate(); SetupModel.shared.reload()
            let brandNew = await store(newRoot)
            check(savedSites(newRoot) == [], "new library (after an interrupted first launch): saved with no web inspection sites (\(savedSites(newRoot).map { "\($0)" } ?? "field missing"))")
            brandNew.shutdown()

            // A fresh library: no web line in the briefing, and a request to inspect is never carried out.
            let freshRoot = try library("fresh", legacyPreferences: false)
            let fresh = await store(freshRoot)
            let socketsBefore = socketsNow()
            let freshBriefing = await turn(fresh, #"<<INSPECT_WEB {"url":"https://fixture-1.example.invalid/","steps":[]}>>"#)
            check(!freshBriefing.isEmpty && !freshBriefing.contains("Web inspection: on") && !freshBriefing.contains("WEB INSPECTION") && !freshBriefing.contains("fixture-1.example.invalid"),
                  "fresh library: the briefing has no web inspection and no preset site")
            _ = await wait(15) { fresh.conversation.messages.contains { $0.author == "Web inspection" } }
            let webMessages = fresh.conversation.messages.filter { $0.author == "Web inspection" }.map { String($0.text.prefix(100)) }
            check((transports["claude"]?.briefings.count ?? 0) >= 2 && (transports["claude"]?.replies.isEmpty ?? false),
                  "fresh library: the message went to Claude, and Claude's reply asking to inspect a site was delivered (authors \(fresh.conversation.messages.map(\.author)))")
            check(webMessages.isEmpty && inspections(freshRoot).isEmpty && socketsNow() - socketsBefore == 0,
                  "fresh library: a teammate's request to inspect a site is not carried out (inspection messages \(webMessages), folders \(inspections(freshRoot)))")
            check(savedSites(freshRoot) == [], "fresh library: no site saved")
            fresh.shutdown()

            // A saved sites value that can't be read: the library still opens, with web inspection off.
            let badRoot = try library("unreadable-sites", legacyPreferences: false, sitesValue: "fixture-1.example.invalid")
            let bad = await store(badRoot)
            let badBriefing = await turn(bad)
            check(bad.storageError == nil && !badBriefing.isEmpty && !badBriefing.contains("Web inspection: on"),
                  "unreadable web sites value: the library opens, with web inspection off (\(bad.storageError ?? "opened"))")
            bad.shutdown()

            // Authorized fail-closed migration: a legacy missing list stays empty after restart.
            let oldRoot = try library("existing", legacyPreferences: true)
            check(savedSites(oldRoot) == nil, "existing library: saved the way 237403a saved it (no sites field)")
            let old = await store(oldRoot)
            let oldBriefing = await turn(old)
            // Claude's lean briefing names the count and the tool; the sites themselves are the saved ones (checked below).
            check(!oldBriefing.contains("Web inspection: on") && !oldBriefing.contains("(INSPECT_WEB)"),
                  "legacy missing sites: web inspection stays off")
            old.shutdown()
            // The restart: the library exactly as the first launch saved it, opened by a new store.
            let restartedRoot = base.appendingPathComponent("web-existing-restarted", isDirectory: true)
            try files.copyItem(at: oldRoot, to: restartedRoot)
            AgentBriefing.folderOverride = restartedRoot.appendingPathComponent("About You", isDirectory: true)
            SetupModel.folderOverride = restartedRoot.appendingPathComponent("Setup", isDirectory: true)
            UserIdentity.invalidate(); SetupModel.shared.reload()
            let oldAgain = await store(restartedRoot)
            let againBriefing = await turn(oldAgain)
            print("after restart: \(oldAgain.conversation.messages.count) messages; teammates \(transports.keys.sorted())")
            check(savedSites(oldRoot) == [] && !againBriefing.contains("Web inspection: on"),
                  "legacy missing sites: empty list persists after restart")
            oldAgain.shutdown()
            let explicitSites = ["second.example.invalid", "first.example.invalid"]
            let explicitRoot = try library("explicit-sites", legacyPreferences: false, sitesValue: explicitSites)
            let explicitStore = await store(explicitRoot)
            let explicitBriefing = await turn(explicitStore)
            check(savedSites(explicitRoot) == explicitSites && explicitBriefing.contains("Web inspection: on, for 2 approved site(s)"), "explicit saved list retains its exact values and ordering")
            explicitStore.shutdown()
            let explicitAgain = await store(explicitRoot)
            check(savedSites(explicitRoot) == explicitSites, "explicit saved sites remain unchanged after reopening")
            explicitAgain.shutdown()
            let exactSites = ["Mixed.example.invalid", "other.example.invalid", "Mixed.example.invalid"]
            let exactData = try JSONSerialization.data(withJSONObject: ["webInspectionSites": exactSites])
            let exact = try JSONDecoder().decode(WorkspacePreferences.self, from: exactData)
            check(exact.webInspectionSites == exactSites && (try? JSONDecoder().decode(WorkspacePreferences.self, from: JSONEncoder().encode(exact)).webInspectionSites) == exactSites, "explicit saved list keeps spelling, order, duplicates through decode and encode")
            let legacyRoom = Conversation()
            var legacyWorkspace = ConversationWorkspace(activeID: legacyRoom.id, conversations: [legacyRoom])
            legacyWorkspace.version = 1
            var legacyJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyWorkspace)) as! [String: Any]
            legacyJSON.removeValue(forKey: "preferences")
            let withoutPreferences = try JSONDecoder().decode(ConversationWorkspace.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
            check(withoutPreferences.preferences.webInspectionSites.isEmpty, "legacy missing entire preferences object grants no sites")

        }

        // MARK: 4. Folders where deleting skips asking
        section = "4 folders"
        do {
            try files.createDirectory(at: URL(fileURLWithPath: home).appendingPathComponent("Projects/old-build"), withIntermediateDirectories: true)
            func deleting(_ settings: ComputerAccessSettings) -> AskFirstDecision {
                let request = try! ComputerRequest.validate(["action": "shell", "command": "rm -rf ~/Projects/old-build", "cwd": home])
                return AskFirstPolicy.evaluate(ComputerActionContext(request: request, projectFolders: settings.projectFolders, home: home), settings: settings)
            }
            let freshFolder = folder("folders-fresh")
            let fresh = open(freshFolder)
            check(fresh.settings.projectFolders.isEmpty, "fresh library: no folder approved (\(fresh.settings.projectFolders))")
            check(deleting(fresh.settings).needsApproval, "fresh library: deleting inside ~/Projects asks first (\(deleting(fresh.settings)))")
            check(open(freshFolder).settings.projectFolders.isEmpty, "fresh library, after a restart: still no folder approved")
            let interrupted = open(try interruptedFolder("folders-interrupted"))
            check(interrupted.settings.projectFolders.isEmpty && deleting(interrupted.settings).needsApproval, "interrupted first launch: no folder approved; deleting asks first")
            let existing = try interruptedFolder("folders-existing")
            try legacyEncoder.encode(LegacySettings(enabledAgents: ["claude": true], rules: AskFirstPolicy.defaultRules, idleSeconds: 20, projectFolders: ["~/Projects", "~/Work"], disabledConnections: [])).write(to: settingsFile(existing))
            let kept = open(existing), keptAgain = open(existing)
            check(kept.settings.projectFolders == ["~/Projects", "~/Work"] && keptAgain.settings.projectFolders == ["~/Projects", "~/Work"] && !deleting(kept.settings).needsApproval,
                  "existing library: folders the user approved stay approved, across a restart (\(kept.settings.projectFolders))")
            // A folder the person approves in a fresh library takes effect.
            fresh.update { $0.projectFolders.append("~/Projects") }
            check(!deleting(open(freshFolder).settings).needsApproval, "fresh library: a folder the person adds is saved and approved")
        }

        print("sections with a failure: \(failedSections.sorted())")
        print("BetaSafeDefaults2Tests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
