import AppKit
import Foundation
import SwiftUI

/// A window origin well outside every display (the union of all screens), so a test window
/// never appears on Jason's desktop whatever his display layout.
@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

/// Every call a teammate's transport gets, so the test can show that opening Settings only
/// reads connection status and never connects, sends, stops or patches anything.
@MainActor final class RecordingTransport: NativeAgentTransport {
    static var log: [(agent: String, call: String)] = []
    let agent: String
    private var connected = false
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        Self.log.append((agent, "connect")); connected = true
        throw nativeFailure("Recording transport: connecting is not allowed in this test.")
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.log.append((agent, "send")); throw nativeFailure("Recording transport: sending is not allowed in this test.")
    }
    func stop() async throws { Self.log.append((agent, "stop")) }
    func stopPrevious() async throws { Self.log.append((agent, "stopPrevious")) }
    /// Closing a transport that never connected opens nothing and sends nothing.
    func close() { Self.log.append((agent, connected ? "close-after-connect" : "close")) }
    func connectionDetail() async throws -> ConnectionDetail {
        Self.log.append((agent, "connectionDetail"))
        return ConnectionDetail(agent: agent, installed: true, signedIn: false, account: "Fixture, not an account reading", model: "Not reported", effort: "Not reported", speed: "Not reported", permissions: "Fixture", usage: [], models: [])
    }
}

// Settings redesign step 2, item 3: upgrade safety. The library starts with room overrides
// and app defaults saved by step 1 (1d12d36's own store, Settings setter and Team panel:
// Tests/Fixtures/SettingsUpgrade-1d12d36), plus Eve and Hedy overrides saved by this build.
// Opening the redesigned Settings (every section, every teammate, with its connection check on)
// and the room Team panel, then closing them without changing anything:
// - leaves every override, app default and earlier preview pick exactly as saved, in memory and
//   on disk, and Settings itself writes nothing to the library;
// - never writes back to OpenClaw: the only transport calls are status reads (connectionDetail),
//   OpenClaw's own status read makes no gateway request, and nothing in the settings code can
//   reach a transport or a gateway setting.
// Both library formats. Synthetic data only; every transport is a recording fake.
@main struct SettingsStep2UpgradeTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        func spin(_ n: Int = 2) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let fixture = cwd.appendingPathComponent("Tests/Fixtures/SettingsUpgrade-1d12d36")
        /// A source file's code without its comment lines (comments may name what code must not do).
        func source(_ name: String) -> String {
            let text = (try? String(contentsOf: cwd.appendingPathComponent("Sources/Silkwire/" + name), encoding: .utf8)) ?? ""
            return text.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        }

        // MARK: Nothing in the settings code can reach OpenClaw.
        let openClaw = source("NativeEveTransport.swift")
        let detailBody: String = {
            guard let start = openClaw.range(of: "func connectionDetail() async throws -> ConnectionDetail {") else { return "" }
            let rest = openClaw[start.upperBound...]
            return String(rest[..<(rest.range(of: "\n    }\n")?.lowerBound ?? rest.endIndex)])
        }()
        check(!detailBody.isEmpty && !detailBody.contains("request(") && !detailBody.contains("socket") && !detailBody.contains("send("),
              "OpenClaw's status read (connectionDetail) makes no gateway request")
        let settingsCode = ["TeammateDefaults.swift", "TeammateDefaultsView.swift", "TeamSettings.swift", "TeamSettingsView.swift", "MemorySettings.swift"].map(source).joined()
        check(!settingsCode.contains("sessions.patch") && !settingsCode.contains("transport") && !settingsCode.contains("command([") && !settingsCode.contains("thinkingLevel") && !settingsCode.contains("fastMode"),
              "the settings code never reaches a transport, a room command or an OpenClaw session setting")
        let sourceNames = (try? FileManager.default.contentsOfDirectory(atPath: cwd.appendingPathComponent("Sources/Silkwire").path))?.filter { $0.hasSuffix(".swift") } ?? []
        let allSources = sourceNames.map(source).joined()
        // Claude's fast mode is one --settings flag. OpenClaw never receives it, and only the
        // room reads the captured map back out to apply it on the session that already exists.
        check(!allSources.contains("thinkingLevel"), "no Silkwire code names an OpenClaw thinking level")
        let fastModeFiles = sourceNames.filter { source($0).contains("fastMode") }
        check(fastModeFiles == ["TeammateLaunch.swift"], "fastMode is Claude's settings flag only, in TeammateLaunch.swift; got \(fastModeFiles)")
        let teamReads = sourceNames.filter { source($0).contains("[\"teamSettings\"]") }
        check(teamReads == ["NativeRoom.swift"], "only NativeRoom reads the captured teamSettings map; got \(teamReads)")
        let gateway = source("NativeEveTransport.swift") + source("RemoteOpenClaw.swift")
        check(!gateway.contains("fastMode") && !gateway.contains("thinkingLevel"), "Eve and remote OpenClaw never send fast mode or a thinking level")

        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://hedy.synthetic.invalid/")
        RemoteOpenClawCatalog.records = [hedy]
        defer { RemoteOpenClawCatalog.records = [] }

        for format in ["sqlite", "json"] {
            let root = try NativeTemporaryDirectory.createWorkspace()
            defer { try? FileManager.default.removeItem(at: root) }
            let from = fixture.appendingPathComponent(format)
            for item in try FileManager.default.contentsOfDirectory(atPath: from.path) {
                try FileManager.default.copyItem(at: from.appendingPathComponent(item), to: root.appendingPathComponent(item))
            }
            let factory: NativeRoom.Factory = { agent, _ in RecordingTransport(agent: agent) }

            /// The saved settings on disk, as text: each room's overrides and earlier picks, and the
            /// app defaults. Read straight from the file (sqlite3 -readonly / the JSON file).
            func disk() throws -> [String: String] {
                var rooms: [[String: Any]] = [], preferences: [String: Any] = [:]
                if format == "json" {
                    let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("workspace.json"))) as! [String: Any]
                    rooms = raw["conversations"] as? [[String: Any]] ?? []
                    preferences = raw["preferences"] as? [String: Any] ?? [:]
                } else {
                    func query(_ sql: String) throws -> [String] {
                        let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
                        job.arguments = ["-readonly", root.appendingPathComponent("SQLite Library/Library.sqlite").path, sql]
                        let out = Pipe(); job.standardOutput = out; try job.run(); job.waitUntilExit()
                        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
                    }
                    rooms = try query("select body from conversations").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                    let workspace = try query("select value from meta where key = 'workspace'").first ?? "{}"
                    preferences = ((try? JSONSerialization.jsonObject(with: Data(workspace.utf8))) as? [String: Any])?["preferences"] as? [String: Any] ?? [:]
                }
                func text(_ value: Any?) -> String {
                    guard let value, let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "none" }
                    return String(decoding: data, as: UTF8.self)
                }
                var result = ["app defaults": text(preferences["teammateDefaults"])]
                for room in rooms {
                    let title = room["title"] as? String ?? "?"
                    result[title + " overrides"] = text(room["teamOverrides"])
                    result[title + " picks"] = text(room["teamSettings"])
                }
                return result
            }

            // Stage A: the step-1 library opens; this build adds an Eve and a Hedy override.
            var store: ConversationStore! = ConversationStore(directory: root, transportFactory: factory, sqlite: format == "sqlite")
            check(store.storageError == nil, "\(format): the step-1 profile opens")
            func room(_ title: String) -> UUID { store.conversations.first { $0.title == title }?.id ?? UUID() }
            let alpha = room("Alpha"), bravo = room("Bravo"), charlie = room("Charlie")
            check(store.roomOverride("codex", in: alpha) == RoomTeammateSetting(effort: "medium") && store.roomOverride("claude", in: bravo) == RoomTeammateSetting(model: "fixture-opus")
                  && store.appDefault("claude") == RoomTeammateSetting(model: "fixture-sonnet", effort: "medium") && store.legacyPreviewPick("claude", in: charlie) == RoomTeammateSetting(effort: "low"),
                  "\(format): step 1's overrides, app default and earlier pick are read as saved")
            check(store.effectiveSetting("claude", in: bravo).setting == RoomTeammateSetting(model: "fixture-opus", effort: "medium")
                  && store.effectiveSetting("claude", in: bravo).source(.effort) == .app, "\(format): Bravo's model-only override still leaves effort on the app default")
            // Eve and Hedy no longer take new settings. An earlier build may already have
            // saved some; opening Settings must leave those bytes alone.
            store.updateConversation(alpha) { room in
                var overrides = room.teamOverrides ?? [:]
                overrides["eve"] = RoomTeammateSetting(speed: "fast")
                room.teamOverrides = overrides
            }
            store.updateConversation(bravo) { room in
                var overrides = room.teamOverrides ?? [:]
                overrides[hedy.agent] = RoomTeammateSetting(effort: "low")
                room.teamOverrides = overrides
            }
            store.setRoomOverride("fast", .speed, for: "eve", in: alpha)
            store.setRoomOverride("low", .effort, for: hedy.agent, in: bravo)
            guard store.save() else { check(false, "\(format): stage A save"); continue }
            store.shutdown(); store = nil

            // Stage B: open the library again, open Settings and the Team panel, close them.
            let saved = try disk()
            check(saved["Alpha overrides"] == #"{"codex":{"effort":"medium"},"eve":{"speed":"fast"}}"# && saved["Bravo overrides"] == "{\"claude\":{\"model\":\"fixture-opus\"},\"\(hedy.agent)\":{\"effort\":\"low\"}}",
                  "\(format): the overrides to protect are on disk: step 1's, plus Eve's and Hedy's")
            store = ConversationStore(directory: root, transportFactory: factory, sqlite: format == "sqlite")
            check(store.storageError == nil, "\(format): the library reopens")
            spin(3)
            let before = try disk()
            let memoryBefore = [alpha, bravo, charlie].map { store.savedConversation($0)?.teamOverrides }
            let appBefore = store.preferences.teammateDefaults
            RecordingTransport.log = []

            let window = NSWindow(contentRect: offscreenRect(width: 1000, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderBack(nil)
            // Settings with its real connection check on (fake transports); notifications off.
            var settings: NSHostingView<UnifiedSettingsView>? = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, checksConnections: true))
            settings!.frame = NSRect(x: 0, y: 0, width: 980, height: 720)
            window.contentView?.addSubview(settings!)
            for section in AppSettingsSection.allCases {
                SettingsNavigation.shared.show(section); spin(2)
                if section == .teammates {
                    for teammate in ["all", "eve", "claude", "codex", hedy.agent] { SettingsNavigation.shared.teammate = teammate; spin(3) }
                }
            }
            // Let the connection check finish before closing.
            for _ in 0..<50 where store.connectionsLoading { spin(1) }
            settings?.removeFromSuperview(); settings = nil; spin()
            // The room Team panel for Eve and for Claude, opened and closed without a choice.
            for agent in ["eve", "claude"] {
                var panel: NSHostingView<TeamSettingsPanel>? = NSHostingView(rootView: TeamSettingsPanel(store: store, selected: .constant(agent), room: alpha))
                panel!.frame = NSRect(x: 0, y: 0, width: 900, height: 450)
                window.contentView?.addSubview(panel!); spin(3)
                panel?.removeFromSuperview(); panel = nil; spin()
            }
            window.close()
            SettingsNavigation.shared.show(.general, teammate: "all")
            spin(3)

            let calls = RecordingTransport.log
            check(calls.contains { $0.call == "connectionDetail" }, "\(format): opening Settings ran its connection check (\(calls.filter { $0.call == "connectionDetail" }.count) status reads, all fakes)")
            check(calls.allSatisfy { ["connectionDetail", "close"].contains($0.call) },
                  "\(format): no transport was connected, sent to, stopped or patched: only status reads (calls: \(Set(calls.map(\.call)).sorted().joined(separator: ", ")))")
            check(!calls.contains { ($0.agent == "eve" || $0.agent == hedy.agent) && $0.call != "connectionDetail" && $0.call != "close" }, "\(format): nothing was written back to Eve's or Hedy's OpenClaw")
            check([alpha, bravo, charlie].map { store.savedConversation($0)?.teamOverrides } == memoryBefore && store.preferences.teammateDefaults == appBefore,
                  "\(format): every room override and app default is unchanged in memory")
            check(try disk() == before, "\(format): Settings wrote nothing: the saved overrides, app defaults and earlier picks on disk are unchanged before any save")
            guard store.save() else { check(false, "\(format): save"); continue }
            store.shutdown(); store = nil
            let after = try disk()
            check(after == before, "\(format): after a save and close, the saved settings are still exactly as they were")
            check(after["Charlie picks"] == #"{"claude":{"effort":"low"}}"# && after["Charlie overrides"] == "none", "\(format): Charlie's earlier pick is still a pick, not an override")
            check(after["app defaults"] == #"{"claude":{"effort":"medium","model":"fixture-sonnet"}}"#, "\(format): the app defaults are exactly step 1's")
        }

        print("SettingsStep2UpgradeTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
