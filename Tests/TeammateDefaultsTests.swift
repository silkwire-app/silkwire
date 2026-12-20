import AppKit
import Foundation
import SwiftUI

// Settings redesign, rule 2: app defaults apply wherever a room has no override for that
// setting; overrides are per setting; later app-default changes reach only settings a room
// never changed; "Use app default" removes the room's override; a saved room choice is never
// overwritten; changing one room leaves the other rooms and the app default unchanged.
// Synthetic library only. Nothing connects (reconnect: false) and no provider is contacted.
/// A window origin well outside every display (the union of all screens), so a test window
/// never appears on Jason's desktop whatever his display layout.
@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

@main struct TeammateDefaultsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }

        // MARK: Resolution, setting by setting
        let app = RoomTeammateSetting(model: "app-model", effort: "high", speed: nil)
        let room = RoomTeammateSetting(model: "room-model", effort: nil, speed: nil)
        let resolved = TeammateDefaults.resolve(override: room, app: app)
        check(resolved.setting == RoomTeammateSetting(model: "room-model", effort: "high", speed: nil), "a room's model override wins; its effort follows the app default")
        check(resolved.source(.model) == .room && resolved.source(.effort) == .app && resolved.source(.speed) == .provider, "each setting says where it comes from")
        check(TeammateDefaults.resolve(override: nil, app: nil).sources.values.allSatisfy { $0 == .provider }, "with nothing set, the provider's default applies")
        check(TeammateDefaults.changing(RoomTeammateSetting(model: "m"), .model, to: nil) == nil, "removing the only override leaves nothing stored")
        check(TeammateDefaults.changing(RoomTeammateSetting(model: "m", effort: "low"), .model, to: nil) == RoomTeammateSetting(effort: "low"), "removing one setting keeps the others")
        check(TeammateDefaults.storing(nil, for: "claude", in: ["claude": room]) == nil, "an emptied map is stored as nothing")
        check(TeammateDefaults.accepts("claude") && TeammateDefaults.accepts("codex") && TeammateDefaults.accepts("grok"), "Claude, Codex and Grok take model, effort and speed")
        for agent in ["eve", "remote-1234", "hedy"] {
            check(!TeammateDefaults.accepts(agent) && TeamSettingsCatalog.access(agent, .model) == .gateway && TeamSettingsCatalog.access(agent, .effort) == .gateway && TeamSettingsCatalog.access(agent, .speed) == .gateway, "\(agent): model, effort and speed are set in the gateway")
        }
        check(TeamSettingsCatalog.gatewayNote(name: "Eve") == "Set in Eve's gateway", "the gateway note is plain words")
        let eveChoices = TeamSettingsCatalog.choices(for: "eve", detail: nil)
        check(eveChoices.models.isEmpty && eveChoices.speeds.isEmpty && eveChoices.efforts == nil, "Eve offers no model, effort or speed picker")

        // MARK: A synthetic library with three rooms
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        let root = try NativeTemporaryDirectory.createWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        var store: ConversationStore! = ConversationStore(directory: root)
        guard var project = store.activeProject, store.storageError == nil else { throw nativeFailure("could not open the synthetic library") }
        project.autoPlaceholder = nil
        project.participants = ["eve", "claude", "codex"]
        guard store.updateProject(project, reconnect: false) else { throw nativeFailure("could not set up the Project") }
        store.renameConversation("Alpha")
        let alpha = store.conversation.id
        guard store.newConversation(title: "Bravo", reconnect: false) else { throw nativeFailure("Bravo") }
        let bravo = store.conversation.id
        guard store.newConversation(title: "Charlie", reconnect: false) else { throw nativeFailure("Charlie") }
        let charlie = store.conversation.id
        guard store.selectConversation(alpha, reconnect: false) else { throw nativeFailure("back to Alpha") }
        let rooms = [alpha, bravo, charlie]
        func model(_ id: UUID) -> String? { store.effectiveSetting("claude", in: id).setting.model }
        func overrides(_ id: UUID) -> [String: RoomTeammateSetting]? { store.savedConversation(id)?.teamOverrides }

        check(rooms.allSatisfy { store.effectiveSetting("claude", in: $0) == TeammateDefaults.resolve(override: nil, app: nil) }, "a new library: every room uses the provider's default")
        check(store.roomsWith("claude").map(\.room.title).sorted() == ["Alpha", "Bravo", "Charlie"], "Settings lists every room Claude is in")

        // 1. An app default reaches every room that has no override.
        check(store.setAppDefault("opus", .model, for: "claude"), "the app default saves")
        check(rooms.allSatisfy { model($0) == "opus" && store.effectiveSetting("claude", in: $0).source(.model) == .app }, "an app default applies in every room without an override")
        check(rooms.allSatisfy { overrides($0) == nil }, "setting an app default writes nothing into any room")
        check(store.effectiveSetting("codex", in: alpha).setting.isDefault, "Claude's app default doesn't touch Codex")

        // 2. Changing one room leaves the other rooms and the app default unchanged.
        let appBefore = store.preferences.teammateDefaults
        store.setRoomOverride("sonnet", .model, for: "claude", in: bravo)
        check(model(bravo) == "sonnet" && store.effectiveSetting("claude", in: bravo).source(.model) == .room, "Bravo's override is in effect in Bravo")
        check(model(alpha) == "opus" && model(charlie) == "opus", "changing Bravo leaves Alpha and Charlie on the app default")
        check(overrides(alpha) == nil && overrides(charlie) == nil, "changing Bravo stores nothing in Alpha or Charlie")
        check(store.preferences.teammateDefaults == appBefore && store.appDefault("claude").model == "opus", "changing Bravo leaves the app default unchanged")

        // 3. A later app-default change reaches only settings a room never changed.
        check(store.setAppDefault("haiku", .model, for: "claude"), "a new app-default model saves")
        check(model(alpha) == "haiku" && model(charlie) == "haiku", "rooms that follow the default get the new model")
        check(model(bravo) == "sonnet" && overrides(bravo)?["claude"] == RoomTeammateSetting(model: "sonnet"), "Bravo's saved model is never overwritten by an app-default change")
        check(store.setAppDefault("high", .effort, for: "claude"), "an app-default effort saves")
        check(store.effectiveSetting("claude", in: bravo).setting == RoomTeammateSetting(model: "sonnet", effort: "high", speed: nil), "Bravo never changed effort, so the new app-default effort reaches it")
        store.setRoomOverride("low", .effort, for: "claude", in: alpha)
        check(store.setAppDefault("max", .effort, for: "claude"), "another app-default effort saves")
        check(store.effectiveSetting("claude", in: alpha).setting.effort == "low" && store.effectiveSetting("claude", in: charlie).setting.effort == "max", "Alpha keeps its own effort; Charlie follows the new default")
        check(store.effectiveSetting("claude", in: alpha).setting.model == "haiku", "Alpha changed only effort, so it still follows the app-default model")

        // 4. "Use app default" removes that room's override, only that setting, only that room.
        store.useAppDefault(.model, for: "claude", in: bravo)
        check(overrides(bravo) == nil && model(bravo) == "haiku" && store.effectiveSetting("claude", in: bravo).source(.model) == .app, "Use app default removes Bravo's model override")
        check(overrides(alpha)?["claude"] == RoomTeammateSetting(effort: "low"), "Use app default in Bravo leaves Alpha's override alone")
        store.setRoomOverride("fast", .speed, for: "claude", in: alpha)
        store.useAppDefault(.effort, for: "claude", in: alpha)
        check(overrides(alpha)?["claude"] == RoomTeammateSetting(speed: "fast"), "removing Alpha's effort keeps Alpha's speed")
        store.useAppDefault(nil, for: "claude", in: alpha)
        check(overrides(alpha) == nil && store.effectiveSetting("claude", in: alpha).setting == store.appDefault("claude"), "Use app default for all leaves Alpha on the app default")
        check(store.appDefault("claude") == RoomTeammateSetting(model: "haiku", effort: "max", speed: nil), "no room action ever changed the app default")

        // 5. Earlier preview picks are not overrides and are never rewritten.
        let legacy = RoomTeammateSetting(model: "legacy-model", effort: "medium")
        store.updateConversation(charlie) { $0.teamSettings = ["claude": legacy] }
        check(store.legacyPreviewPick("claude", in: charlie) == legacy, "Charlie's earlier preview pick stays visible")
        check(model(charlie) == "haiku" && store.effectiveSetting("claude", in: charlie).source(.model) == .app, "an earlier preview pick is not in effect")
        store.setRoomOverride("sonnet", .model, for: "claude", in: charlie)
        store.useAppDefault(nil, for: "claude", in: charlie)
        check(store.savedConversation(charlie)?.teamSettings == ["claude": legacy], "overriding and then using the app default never rewrites the earlier preview pick")

        // 6. Grok takes model, effort and speed. Eve and Hedy take none of the three.
        check(store.setAppDefault("grok-4.7", .model, for: "grok") && store.appDefault("grok").model == "grok-4.7", "Grok's app-default model saves")
        store.setRoomOverride("high", .effort, for: "grok", in: alpha)
        check(overrides(alpha)?["grok"] == RoomTeammateSetting(effort: "high"), "Grok gets a room effort override")
        store.useAppDefault(nil, for: "grok", in: alpha)
        check(overrides(alpha)?["grok"] == nil, "Use app default clears only Grok's room override")
        check(store.setAppDefault(nil, .model, for: "grok") && store.preferences.teammateDefaults?["grok"] == nil, "clearing Grok's app default stores nothing")
        for agent in ["eve", "remote-hedy"] {
            check(!store.setAppDefault("x", .model, for: agent) && !store.setAppDefault("medium", .effort, for: agent) && !store.setAppDefault("fast", .speed, for: agent), "\(agent): no app default (set in the gateway)")
            store.setRoomOverride("fast", .speed, for: agent, in: alpha)
            store.setTeamSetting(RoomTeammateSetting(model: "x", effort: "low", speed: "fast"), for: agent, in: alpha)
            check(overrides(alpha)?[agent] == nil && store.preferences.teammateDefaults?[agent] == nil, "\(agent): a gateway teammate stores nothing")
        }

        // 6c. Item 2 for a model: changing only Model in one room leaves effort and speed on the
        // app default, including later changes to it.
        store.setRoomOverride("sonnet", .model, for: "claude", in: charlie)
        check(store.setAppDefault("fast", .speed, for: "claude"), "a Claude app-default speed saves")
        check(store.effectiveSetting("claude", in: charlie).setting == RoomTeammateSetting(model: "sonnet", effort: "max", speed: "fast")
              && store.effectiveSetting("claude", in: charlie).source(.speed) == .app && store.effectiveSetting("claude", in: charlie).source(.effort) == .app,
              "Charlie changed only model: effort and the new speed both come from the app default")
        check(store.setAppDefault(nil, .speed, for: "claude") && store.effectiveSetting("claude", in: charlie).setting.speed == nil, "removing the app-default speed reaches Charlie too")
        store.useAppDefault(.model, for: "claude", in: charlie)
        check(overrides(charlie) == nil, "Use app default for the model leaves Charlie with nothing of its own")

        // 7. An archived room can't be changed.
        store.updateConversation(charlie) { $0.archived = true }
        store.setRoomOverride("opus", .model, for: "claude", in: charlie)
        check(overrides(charlie) == nil, "an archived room's settings stay as they were")
        store.updateConversation(charlie) { $0.archived = false }

        // 8. The real Team panel in Bravo. Keys move the selection only; no room's choices,
        // and no app default, change from the keyboard. Pickers save through their own controls.
        func fixtureDetail(_ agent: String, _ models: [ConnectionModel]) -> ConnectionDetail {
            ConnectionDetail(agent: agent, installed: true, signedIn: true, account: "Fixture", model: "Fixture", effort: "Fixture", speed: "Standard", permissions: "Fixture", usage: [], models: models)
        }
        store.connectionDetails = [fixtureDetail("codex", [ConnectionModel(id: "sol", name: "Sol", efforts: ["low", "high"]), ConnectionModel(id: "terra", name: "Terra", efforts: ["low"])])]
        check(store.setAppDefault("terra", .model, for: "codex"), "Codex app default saves")
        store.setRoomOverride("low", .effort, for: "codex", in: bravo)
        final class Box { var selected = "codex" }
        let box = Box()
        let window = NSWindow(contentRect: offscreenRect(width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        var host: NSHostingView<TeamSettingsPanel>? = NSHostingView(rootView: TeamSettingsPanel(store: store, selected: Binding(get: { box.selected }, set: { box.selected = $0 }), room: bravo))
        host!.frame = NSRect(x: 0, y: 0, width: 900, height: 560)
        window.contentView?.addSubview(host!)
        window.makeKeyAndOrderFront(nil)
        func spin() { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
            NSApp.postEvent(event, atStart: false)
            while let next = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.1), inMode: .default, dequeue: true) { NSApp.sendEvent(next) }
            spin()
        }
        spin(); spin()
        let overridesBefore = [alpha, bravo, charlie].map { store.teamSetting("codex", in: $0) }
        press(48, "\t"); press(48, "\t", .shift); press(36, "\r"); press(49, " ")
        check([alpha, bravo, charlie].map { store.teamSetting("codex", in: $0) } == overridesBefore && store.appDefault("codex") == RoomTeammateSetting(model: "terra"),
              "keys in Bravo's Team panel change no room's choices and no app default")
        check(box.selected == "codex", "Tab, Shift-Tab, Return and Space in the panel leave the selection on Codex")
        check(store.teamSetting("codex", in: bravo) == RoomTeammateSetting(effort: "low") && store.effectiveSetting("codex", in: alpha).setting.model == "terra",
              "Bravo's saved effort and Alpha's following of the app default are kept as saved")
        store.useAppDefault(nil, for: "codex", in: bravo); spin()
        check(store.teamSetting("codex", in: bravo).isDefault, "Reset to default (the store call the panel's button makes) clears Bravo's saved choices only")
        check(store.appDefault("codex") == RoomTeammateSetting(model: "terra"), "and leaves the app default alone")
        press(53, "\u{1b}")
        host?.removeFromSuperview(); host = nil; window.close(); spin()
        store.connectionDetails = []

        // 9. Everything is on disk as saved: read the saved library file itself.
        store.setRoomOverride("sonnet", .model, for: "claude", in: bravo)
        guard store.save() else { throw nativeFailure("save failed: \(store.storageError ?? "")") }
        let savedApp = store.preferences.teammateDefaults
        let disk = try JSONWorkspacePersister.load(from: root.appendingPathComponent("workspace.json"))
        func saved(_ id: UUID) -> Conversation? { disk.conversations.first { $0.id == id } }
        check(disk.preferences.teammateDefaults == savedApp && savedApp?["claude"] == RoomTeammateSetting(model: "haiku", effort: "max"), "app defaults are saved")
        check(saved(bravo)?.teamOverrides == ["claude": RoomTeammateSetting(model: "sonnet")], "Bravo's override is saved")
        check(saved(alpha)?.teamOverrides == nil, "Alpha saves no override")
        check(saved(charlie)?.teamSettings == ["claude": legacy] && saved(charlie)?.teamOverrides == nil, "Charlie's earlier preview pick is saved as it was, still not an override")
        check(TeammateDefaults.resolve(override: saved(alpha)?.teamOverrides?["claude"], app: disk.preferences.teammateDefaults?["claude"]).setting.model == "haiku"
              && TeammateDefaults.resolve(override: saved(bravo)?.teamOverrides?["claude"], app: disk.preferences.teammateDefaults?["claude"]).setting.model == "sonnet", "from the saved file, each room resolves the same way")
        store = nil

        print("TeammateDefaultsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
