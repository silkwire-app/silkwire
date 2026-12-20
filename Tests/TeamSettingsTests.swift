import AppKit
import Foundation
import SwiftUI

@MainActor private final class KeyBox {
    var selected: String, closed = 0, sent = 0
    init(selected: String) { self.selected = selected }
}

// Per-chat Team settings: what the panel offers, what it warns about, and that a chat keeps
// its choices. Everything here is synthetic. No provider is contacted.
@main struct TeamSettingsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func detail(_ agent: String, models: [ConnectionModel]) -> ConnectionDetail {
            ConnectionDetail(agent: agent, installed: true, signedIn: true, account: "Fixture", model: "Fixture", effort: "Fixture", speed: "Standard", permissions: "Fixture", usage: [], models: models)
        }

        // Who can be changed from Silkwire.
        check(TeamSettingsCatalog.isManaged("eve"), "Eve is managed by OpenClaw")
        check(TeamSettingsCatalog.isManaged("hedy"), "a later OpenClaw teammate is managed without new code")
        check(!TeamSettingsCatalog.isManaged("claude") && !TeamSettingsCatalog.isManaged("codex"), "Claude and Codex offer choices")
        check(TeamSettingsCatalog.choices(for: "eve", detail: nil).models.isEmpty, "a managed teammate offers no fake controls")

        // Only reported lists are offered; nothing reported means no models, never a sample list.
        let sample = TeamSettingsCatalog.choices(for: "claude", detail: nil)
        check(!sample.modelsReported && sample.models.isEmpty, "with nothing reported, no model is offered (no sample list)")
        check(TeamSettingsCatalog.efforts(for: RoomTeammateSetting(), choices: sample) == ClaudeLaunch.efforts, "Claude's effort levels are the CLI's fixed set, even when no model was reported")
        check(sample.speeds == ["standard", "fast"], "speed still offers Standard and Fast")
        let reported = TeamSettingsCatalog.choices(for: "codex", detail: detail("codex", models: [ConnectionModel(id: "a", name: "Alpha", efforts: ["low", "high"]), ConnectionModel(id: "b", name: "Beta", efforts: ["low"])]))
        check(reported.modelsReported && reported.models.map(\.name) == ["Alpha", "Beta"], "a reported catalog is offered as reported")
        check(TeamSettingsCatalog.efforts(for: RoomTeammateSetting(model: "b"), choices: reported) == ["low"], "a model offers only its own effort levels")
        check(TeamSettingsCatalog.efforts(for: RoomTeammateSetting(), choices: reported) == ["low"], "Default offers only levels every model supports")
        let bare = TeamSettingsCatalog.choices(for: "codex", detail: detail("codex", models: [ConnectionModel(id: "c", name: "Gamma", efforts: [])]))
        check(TeamSettingsCatalog.efforts(for: RoomTeammateSetting(model: "c"), choices: bare).isEmpty, "a model reporting no levels gets none invented")
        check(TeamSettingsCatalog.efforts(for: RoomTeammateSetting(), choices: bare).isEmpty, "Default invents no levels either")
        check(bare.modelsReported, "a reported model counts as reported even without levels")

        // Changing the model never keeps an effort it can't honour.
        let dropped = TeamSettingsCatalog.choosing(model: "b", from: RoomTeammateSetting(model: "a", effort: "high", speed: "fast"), choices: reported)
        check(dropped.model == "b" && dropped.effort == nil && dropped.speed == "fast", "an unsupported effort is dropped; speed is kept")
        let kept = TeamSettingsCatalog.choosing(model: "b", from: RoomTeammateSetting(model: "a", effort: "low"), choices: reported)
        check(kept.effort == "low", "a supported effort is kept")

        // An unreported pick can never reach a saved chat once real choices arrive.
        let leaked = TeamSettingsCatalog.sanitized(RoomTeammateSetting(model: "GPT-6.1 Sol", effort: "max", speed: "fast"), choices: reported)
        check(leaked.model == nil && leaked.effort == nil, "an unreported model and unsupported effort are dropped before saving")
        check(leaked.speed == "fast", "a real speed is kept")
        let valid = RoomTeammateSetting(model: "a", effort: "high", speed: "standard")
        check(TeamSettingsCatalog.sanitized(valid, choices: reported) == valid, "a valid setting is untouched")
        check(TeamSettingsCatalog.sanitized(RoomTeammateSetting(speed: "warp"), choices: reported).speed == nil, "an unknown speed is dropped")

        // The panel fits the window.
        check(TeamSettingsCatalog.panelWidth(available: 1400) == 745, "a wide window gets the full panel")
        check(TeamSettingsCatalog.panelWidth(available: 640) == 608, "a narrow window shrinks the panel")
        check(TeamSettingsCatalog.panelWidth(available: 400) == 520, "the panel keeps a usable minimum")
        check(TeamSettingsCatalog.panelWidth(available: nil) == 745, "no window measurement falls back to full width")

        // The footer matches what really happens.
        check(TeamSettingsCatalog.previewNote(agent: "claude", choices: sample).contains("Model list not reported") && TeamSettingsCatalog.previewNote(agent: "claude", choices: sample).contains("This room keeps its session."), "an unreported Claude list says so, and the room keeps its session")
        check(TeamSettingsCatalog.previewNote(agent: "codex", choices: reported) == "Sent on the next message. This room keeps its session.", "a reported list is sent on the next message and the room keeps its session")
        check(TeamSettingsCatalog.previewNote(agent: "eve", choices: TeamSettingsCatalog.choices(for: "eve", detail: nil), name: "Eve") == "Set in Eve's gateway.", "an OpenClaw teammate is set in the gateway")

        // Tab order.
        let stops = TeamSettingsCatalog.keyStops(agents: ["eve", "codex"], agent: "codex", setting: RoomTeammateSetting(model: "b"), choices: reported)
        check(stops == ["t:eve", "t:codex", "m:", "m:a", "m:b", "e:", "e:low", "s:", "s:standard", "s:fast", "r:"], "Tab visits teammates, then each column, then Reset")
        check(TeamSettingsCatalog.keyStops(agents: ["eve"], agent: "eve", setting: RoomTeammateSetting(), choices: TeamSettingsCatalog.choices(for: "eve", detail: nil)) == ["t:eve"], "an OpenClaw teammate has only the teammate stop")
        check(TeamSettingsCatalog.keyStops(agents: ["grok"], agent: "grok", setting: RoomTeammateSetting(), choices: TeamSettingsCatalog.choices(for: "grok", detail: nil)) == ["t:grok", "e:", "e:low", "e:medium", "e:high"], "Grok with no model list still offers Low, Medium and High, and no Fast")
        check(TeamSettingsCatalog.nextStop(after: "t:eve", in: stops, backward: false) == "t:codex", "Tab moves forward")
        check(TeamSettingsCatalog.nextStop(after: "t:eve", in: stops, backward: true) == "r:", "Shift-Tab wraps backward")
        check(TeamSettingsCatalog.nextStop(after: "r:", in: stops, backward: false) == "t:eve", "Tab wraps forward")
        check(TeamSettingsCatalog.nextStop(after: "gone", in: stops, backward: false) == "t:eve", "a vanished stop restarts at the top")
        check(TeamSettingsCatalog.nextStop(after: nil, in: [], backward: false) == nil, "no stops means no move")

        // Honest costs.
        for level in ["xhigh", "max", "ultra", "ultracode"] { check(TeamSettingsCatalog.costNote(effort: level)?.contains("allowance") == true, "\(level) warns about allowance") }
        for level in ["low", "medium", "high"] { check(TeamSettingsCatalog.costNote(effort: level) == nil, "\(level) carries no warning") }
        check(TeamSettingsCatalog.costNote(speed: "fast") == "Fast uses your plan faster.", "Fast says it uses the plan faster")
        check(TeamSettingsCatalog.costNote(speed: "standard") == nil, "Standard carries no warning")
        check(TeamSettingsCatalog.costNotes(for: RoomTeammateSetting(effort: "max", speed: "fast")).count == 2, "both warnings show together")

        // Plain wording.
        check(TeamSettingsCatalog.usageFallback(for: "claude") == ClaudePlanUsage.missingNote, "Claude's missing meter says the CLI did not return one")
        check(TeamSettingsCatalog.usageFallback(for: "grok") == GrokPlanUsage.missingNote, "Grok's missing meter quotes the CLI and is not a percentage")
        let grokChoices = TeamSettingsCatalog.choices(for: "grok", detail: detail("grok", models: [
            ConnectionModel(id: "grok-4.7", name: "grok-4.7", efforts: GrokSessionPlan.efforts(forModel: "grok-4.7")),
            ConnectionModel(id: "grok-4.7-build-fast", name: "grok-4.7-build-fast", efforts: GrokSessionPlan.efforts(forModel: "grok-4.7-build-fast")),
            ConnectionModel(id: "grok-4.5", name: "grok-4.5", efforts: GrokSessionPlan.efforts(forModel: "grok-4.5"))
        ]))
        let droppedFast = TeamSettingsCatalog.choosing(model: "grok-4.5", from: RoomTeammateSetting(model: "grok-4.7", effort: "xhigh", speed: "fast"), choices: grokChoices, agent: "grok")
        check(droppedFast.model == "grok-4.5" && droppedFast.effort == nil && droppedFast.speed == nil, "switching to a model without Extra high drops that effort, and Grok keeps no speed")
        check(TeamSettingsCatalog.offeredSpeeds(agent: "grok", setting: RoomTeammateSetting(model: "grok-4.7"), choices: grokChoices).isEmpty, "Grok has no Speed switch; Fast is the model id")
        check(TeamSettingsCatalog.keyStops(agents: ["grok"], agent: "grok", setting: RoomTeammateSetting(model: "grok-4.7-build-fast"), choices: grokChoices).filter { $0.hasPrefix("s:") }.isEmpty, "Grok's page has no speed stops even when a -fast model was reported")
        let claudeModels = TeamSettingsCatalog.choices(for: "claude", detail: detail("claude", models: [
            ConnectionModel(id: "default", name: "Default", efforts: [], supportsFastMode: true),
            ConnectionModel(id: "haiku", name: "Haiku", efforts: [])
        ]))
        check(TeamSettingsCatalog.offeredSpeeds(agent: "claude", setting: RoomTeammateSetting(), choices: claudeModels).contains("fast"), "with nothing selected, Claude offers Fast when the default row says so")
        check(!TeamSettingsCatalog.offeredSpeeds(agent: "claude", setting: RoomTeammateSetting(model: "haiku"), choices: claudeModels).contains("fast"), "a Claude model that did not report Fast is not offered Fast")
        check(claudeModels.models.map(\.name) == ["Default", "Haiku"], "Claude's picker names are the ones list_models reported")
        check(TeamSettingsCatalog.label("xhigh", agent: "grok") == "Extra high" && TeamSettingsCatalog.label("xhigh") == "xHigh" && TeamSettingsCatalog.label("ultracode") == "Ultracode", "Grok says Extra high; Claude says xHigh; Ultracode keeps its name")
        check(TeamSettingsCatalog.summary(TeammateDefaults.resolve(override: nil, app: nil), agent: "codex", choices: reported) == "Provider default", "an untouched teammate with no app default reads Provider default")
        check(TeamSettingsCatalog.summary(TeammateDefaults.resolve(override: nil, app: RoomTeammateSetting(model: "a")), agent: "codex", choices: reported) == "App default", "a room that follows an app default says so")
        check(TeamSettingsCatalog.summary(TeammateDefaults.resolve(override: RoomTeammateSetting(model: "a", effort: "xhigh", speed: "fast"), app: nil), agent: "codex", choices: reported) == "This room: Alpha · xHigh · Fast", "a summary uses plain names and says it is this room's")
        check(TeamSettingsCatalog.summary(TeammateDefaults.resolve(override: nil, app: nil), agent: "eve", choices: sample) == "Managed by OpenClaw", "a managed teammate says so")

        // Each chat keeps its own choices, and old libraries still open.
        var room = Conversation()
        room.teamSettings = ["codex": RoomTeammateSetting(model: "a", effort: "max", speed: "fast")]
        let other = Conversation()
        let decoded = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(room))
        check(decoded.teamSettings?["codex"] == room.teamSettings?["codex"], "a chat's settings survive saving and reopening")
        check(other.teamSettings == nil, "another chat is unaffected")
        var plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(other)) as! [String: Any]
        check(plain["teamSettings"] == nil, "an untouched chat stores nothing")
        check((try? JSONDecoder().decode(Conversation.self, from: JSONSerialization.data(withJSONObject: plain))) != nil, "a chat saved before this feature still opens")
        plain["teamSettings"] = "unreadable"
        let damaged = try? JSONDecoder().decode(Conversation.self, from: JSONSerialization.data(withJSONObject: plain))
        check(damaged != nil && damaged?.teamSettings == nil, "an unreadable setting falls back to defaults and never blocks the library")

        // Real key events on the real event path, with the real composer view behind the panel.
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        let ownsKeyRoot = !WorkspaceEnvironment.current.agentTest
        let keyRoot: URL
        if ownsKeyRoot { keyRoot = try NativeTemporaryDirectory.createWorkspace() }
        else { keyRoot = WorkspaceEnvironment.current.library }
        defer { if ownsKeyRoot { try? FileManager.default.removeItem(at: keyRoot) } }
        let keyStore = ConversationStore(directory: keyRoot)
        guard var keyProject = keyStore.activeProject, keyStore.storageError == nil else { throw nativeFailure("Team settings fixture could not open its synthetic Project") }
        check(keyStore.teamSettingsAgents.isEmpty, "a fresh placeholder offers no invented teammates")
        // These key-event checks require a configured team, not the onboarding placeholder.
        keyProject.autoPlaceholder = nil
        guard keyStore.updateProject(keyProject, reconnect: false), keyStore.teamSettingsAgents.count >= 2 else { throw nativeFailure("Team settings fixture could not configure at least two teammates") }
        let keyAgents = keyStore.teamSettingsAgents
        let box = KeyBox(selected: keyAgents[0])
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 900, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let composer = AttachmentTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 40))
        composer.send = { box.sent += 1 }
        window.contentView?.addSubview(composer)
        // Never activate: a test must not take focus from Jason. Key-window status inside this
        // process is enough for AppKit to route a posted key to the first responder.
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(composer)
        func spin() { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [], to target: NSWindow? = nil) {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: (target ?? window).windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { return }
            // AppKit's Double timestamp can shift slightly in the queue; the Core Graphics one doesn't.
            let stamp = event.cgEvent?.timestamp, windowNumber = event.windowNumber
            NSApp.postEvent(event, atStart: false)
            var matched = false
            while let next = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.1), inMode: .default, dequeue: true) {
                NSApp.sendEvent(next)
                if next.type == .keyDown, next.keyCode == code, next.windowNumber == windowNumber, stamp != nil, next.cgEvent?.timestamp == stamp { matched = true; break }
            }
            check(matched, "the posted key \(code) was delivered, not lost in the queue")
            spin()
        }
        // The real panel follows its window as the window resizes.
        let sizing = NSWindow(contentRect: NSRect(x: -6000, y: -5000, width: 1000, height: 520), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        sizing.isReleasedWhenClosed = false
        let sizedPanel = NSHostingView(rootView: TeamSettingsPanel(store: keyStore, selected: .constant(keyAgents[0])))
        sizing.contentView?.addSubview(sizedPanel)
        spin(); spin()
        check(sizedPanel.fittingSize.width == 745, "a wide window gets the full panel on screen")
        sizing.setFrame(NSRect(x: -6000, y: -5000, width: 640, height: 520), display: true)
        spin(); spin()
        check(sizedPanel.fittingSize.width == 608, "the panel narrows when its window does")
        sizing.setFrame(NSRect(x: -6000, y: -5000, width: 1000, height: 520), display: true)
        spin(); spin()
        check(sizedPanel.fittingSize.width == 745, "the panel widens again when its window does")
        sizedPanel.removeFromSuperview()
        spin()
        press(7, "x")
        check(composer.string == "x", "control: with no panel, a real key reaches the composer")

        let selection = Binding<String>(get: { MainActor.assumeIsolated { box.selected } }, set: { value in MainActor.assumeIsolated { box.selected = value } })
        let host = NSHostingView(rootView: TeamSettingsPanel(store: keyStore, selected: selection, close: { box.closed += 1 }))
        host.frame = NSRect(x: 0, y: 60, width: 900, height: 450)
        window.contentView?.addSubview(host)
        spin(); spin()
        check(keyAgents.count >= 2, "the fixture has at least two teammates")
        let before0 = keyStore.teamSetting(keyAgents[0]), before1 = keyStore.teamSetting(keyAgents[1])
        press(48, "\t")
        check(box.selected == keyAgents[1], "Tab alone moves the selection with the ring, so they never point at different teammates")
        press(36, "\r")
        check(box.selected == keyAgents[1] && keyStore.teamSetting(keyAgents[0]) == before0 && keyStore.teamSetting(keyAgents[1]) == before1,
              "Return on a teammate keeps that teammate and changes nobody's settings")
        press(48, "\t", .shift)
        check(box.selected == keyAgents[0], "Shift-Tab alone moves the selection back too")
        press(49, " ")
        check(box.selected == keyAgents[0] && keyStore.teamSetting(keyAgents[0]) == before0, "Space on a teammate keeps that teammate and changes nothing")
        press(12, "q"); press(36, "\r"); press(76, "\r")
        check(composer.string == "x", "Tab, Return, Space and letters never reach the composer behind the panel")
        press(36, "\r", .command)
        check(box.sent == 0, "Command-Return never sends from behind the panel")
        check(["v", "x", "z", "V"].allSatisfy { TeamSettingsCatalog.panelHoldsCommand($0) } && !["q", "w", "h", "m"].contains { TeamSettingsCatalog.panelHoldsCommand($0) }, "paste, cut and undo stay with the panel while quit and close still work")
        let secondWindow = NSWindow(contentRect: NSRect(x: -6000, y: -5000, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        secondWindow.isReleasedWhenClosed = false
        let otherComposer = AttachmentTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 40))
        secondWindow.contentView?.addSubview(otherComposer)
        secondWindow.makeKeyAndOrderFront(nil); secondWindow.makeFirstResponder(otherComposer); spin()
        press(6, "z", [], to: secondWindow)
        check(otherComposer.string == "z", "the panel leaves keys in another window alone")
        secondWindow.close(); window.makeKeyAndOrderFront(nil); spin()
        press(53, "\u{1b}")
        check(box.closed == 1, "Escape closes the panel")
        host.removeFromSuperview()
        spin(); spin()
        press(16, "y")
        check(composer.string == "xy", "with the panel gone, keys return to the composer")
        press(36, "\r", .command)
        check(box.sent == 1, "control: with the panel gone, Command-Return sends again")
        window.close()

        print("TeamSettingsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
