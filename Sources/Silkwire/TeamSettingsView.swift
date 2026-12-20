import SwiftUI

extension ConversationStore {
    /// Who can be set up in this chat: everyone, or just the one teammate in a one-on-one.
    // A fresh library's placeholder has no teammates yet; don't invent three (onboarding review).
    var teamSettingsAgents: [String] { conversation.focusedAgent.map { [$0] } ?? (participants.isEmpty && activeProject?.autoPlaceholder != true ? ["eve", "claude", "codex"] : participants) }
    /// This room's own overrides for one teammate (the Team panel). Empty means "follow the app
    /// default" for every setting. Earlier preview picks live apart, in `legacyPreviewPick`.
    func teamSetting(_ agent: String) -> RoomTeammateSetting { roomOverride(agent) }
    func setTeamSetting(_ setting: RoomTeammateSetting, for agent: String) { setTeamSetting(setting, for: agent, in: nil) }
    // One room's settings, by room ID (a pane's settings drawer; nil is the open room).
    // Messages already sent keep the settings captured when Send was pressed.
    func teamSettingsAgents(in id: UUID?) -> [String] {
        guard let id, id != conversation.id, let room = savedConversation(id) else { return teamSettingsAgents }
        let roster = participants(in: room, project: room.projectID.flatMap(savedProject))
        return room.focusedAgent.map { [$0] } ?? (roster.isEmpty ? ["eve", "claude", "codex"] : roster)
    }
    func teamSetting(_ agent: String, in id: UUID?) -> RoomTeammateSetting { roomOverride(agent, in: id) }
    /// Replaces one teammate's overrides in one room. Only that room changes; the app default
    /// and every other room are untouched. The earlier preview pick is never rewritten.
    func setTeamSetting(_ setting: RoomTeammateSetting, for agent: String, in id: UUID?) {
        guard TeammateDefaults.accepts(setting, for: agent), storageError == nil else { return }
        let roomID = id ?? conversation.id
        guard savedConversation(roomID) != nil else { return }
        updateConversation(roomID) { room in room.teamOverrides = TeammateDefaults.storing(setting, for: agent, in: room.teamOverrides) }
        scheduleSave()
    }
}

struct PanelWindowReader: NSViewRepresentable {
    var found: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView { let view = NSView(); report(view); return view }
    func updateNSView(_ view: NSView, context: Context) { report(view) }
    private func report(_ view: NSView) { DispatchQueue.main.async { [weak view] in if let window = view?.window { found(window) } } }
}

