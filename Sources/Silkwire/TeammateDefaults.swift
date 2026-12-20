import Foundation

/// One of the three choices a teammate has in a room.
enum TeammateSettingField: String, CaseIterable, Identifiable {
    case model, effort, speed
    var id: String { rawValue }
    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

extension RoomTeammateSetting {
    subscript(field: TeammateSettingField) -> String? {
        get {
            switch field { case .model: return model; case .effort: return effort; case .speed: return speed }
        }
        set {
            switch field { case .model: model = newValue; case .effort: effort = newValue; case .speed: speed = newValue }
        }
    }
}

/// Where the value a room would use for one setting comes from.
enum TeammateSettingSource: Equatable {
    /// This room changed this setting (Team panel). App-default changes never reach it.
    case room
    /// The app default in Settings › Teammates.
    case app
    /// Neither: the provider's own default.
    case provider
}

/// What a room would use for one teammate, setting by setting, and why.
struct EffectiveTeammateSetting: Equatable {
    var setting = RoomTeammateSetting()
    var sources: [TeammateSettingField: TeammateSettingSource] = [:]
    func source(_ field: TeammateSettingField) -> TeammateSettingSource { sources[field] ?? .provider }
}

/// App defaults and room overrides. The room sends the effective setting on the next message.
/// Saving a setting does not disconnect a teammate or start a new session.
///
/// Rules (Jason):
/// - An app default applies wherever a room has no override for that setting.
/// - A room override is per setting. A later app-default change reaches only the settings
///   a room never changed.
/// - "Use app default" removes that room's override. A saved room choice is never overwritten.
/// - Picks saved by the Team panel preview (`Conversation.teamSettings`) are not overrides.
enum TeammateDefaults {
    /// Whether a room or the app default may set this setting for this teammate. Claude, Codex
    /// and Grok: all three, sent on the next message. Eve, Hedy and any later gateway teammate: none.
    static func accepts(_ agent: String, _ field: TeammateSettingField) -> Bool { TeamSettingsCatalog.access(agent, field) == .silkwire }
    /// Whether this teammate takes any room or app-default setting at all.
    static func accepts(_ agent: String) -> Bool { TeammateSettingField.allCases.contains { accepts(agent, $0) } }
    /// Whether every value in `setting` is one this teammate takes.
    static func accepts(_ setting: RoomTeammateSetting, for agent: String) -> Bool {
        TeammateSettingField.allCases.allSatisfy { setting[$0] == nil || accepts(agent, $0) }
    }

    static func resolve(override: RoomTeammateSetting?, app: RoomTeammateSetting?) -> EffectiveTeammateSetting {
        var result = EffectiveTeammateSetting()
        for field in TeammateSettingField.allCases {
            if let value = override?[field] { result.setting[field] = value; result.sources[field] = .room }
            else if let value = app?[field] { result.setting[field] = value; result.sources[field] = .app }
            else { result.sources[field] = .provider }
        }
        return result
    }

    /// One field changed, everything else kept. nil means "nothing overridden" (stores nothing).
    static func changing(_ current: RoomTeammateSetting?, _ field: TeammateSettingField, to value: String?) -> RoomTeammateSetting? {
        var next = current ?? RoomTeammateSetting()
        next[field] = value
        return next.isDefault ? nil : next
    }

    /// Writes one teammate's entry into a by-teammate map, dropping empty entries and maps.
    static func storing(_ setting: RoomTeammateSetting?, for agent: String, in map: [String: RoomTeammateSetting]?) -> [String: RoomTeammateSetting]? {
        var all = map ?? [:]
        all[agent] = (setting?.isDefault ?? true) ? nil : setting
        return all.isEmpty ? nil : all
    }

    /// A model's display name from a reported catalog, or its saved ID when nothing is reported.
    static func modelName(_ id: String, catalog: [ConnectionModel]) -> String { catalog.first { $0.id == id }?.name ?? id }

    /// Plain words for one value, e.g. "Fixture Opus", "xHigh", or "Provider default".
    static func valueLabel(_ value: String?, _ field: TeammateSettingField, catalog: [ConnectionModel], agent: String = "") -> String {
        guard let value else { return TeamSettingsCatalog.defaultLabel(agent.isEmpty ? "claude" : agent) }
        return field == .model ? modelName(value, catalog: catalog) : TeamSettingsCatalog.label(value, agent: agent)
    }

    /// "Fixture Opus · High" for an earlier preview pick, in the order model, effort, speed.
    static func summary(_ setting: RoomTeammateSetting, catalog: [ConnectionModel], agent: String = "") -> String {
        TeammateSettingField.allCases.compactMap { field in setting[field].map { valueLabel($0, field, catalog: catalog, agent: agent) } }.joined(separator: " · ")
    }

    /// A saved choice goes out on the next message. The room's session stays.
    static let sentOnNextMessage = "Sent on the next message. This room keeps its session."
    /// The same promise on the Settings page, which is about every room, not one room.
    static let sentOnNextMessageEverywhere = "Sent on the next message. Each room keeps its session."

    /// The line shown for a room's earlier preview pick. It is kept as it was and is not in effect.
    static func previewPickNote(_ setting: RoomTeammateSetting, catalog: [ConnectionModel]) -> String {
        "Earlier preview pick, kept as saved and not in effect: \(summary(setting, catalog: catalog)). Choose a setting above to make it this room's own."
    }
}

extension ConversationStore {
    /// The app default for one teammate (Settings › Teammates). Empty means the provider's default.
    func appDefault(_ agent: String) -> RoomTeammateSetting { preferences.teammateDefaults?[agent] ?? RoomTeammateSetting() }

    /// Model recorded for this teammate's latest completed reply. Nil when that reply had none.
    /// Read from the stored map; the overview does not scan rooms.
    func lastReplyModel(_ agent: String) -> String? {
        guard let model = preferences.lastReplyModels?[agent]?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { return nil }
        return model
    }

    /// The model a finished reply reported, as its catalog name when one matches the whole string.
    /// "claude-opus-5-5" becomes "Opus 5.5". Periods are not a split. Nil when none was reported.
    static func resolvedReplyModel(agent: String, event: [String: Any], details: [ConnectionDetail]) -> String? {
        let raw = (event["replyModel"] as? String).flatMap { TeammateRunReport.replyModel($0) }
            ?? TeammateRunReport.replyModel(fromDetail: event["message"] as? String)
        guard let raw else { return nil }
        let catalog = details.first { $0.agent == agent }?.models ?? []
        return TeammateDefaults.modelName(raw, catalog: catalog)
    }

    /// This room's own choices for one teammate; nil is the open room.
    func roomOverride(_ agent: String, in id: UUID? = nil) -> RoomTeammateSetting {
        (id.flatMap(savedConversation) ?? conversation).teamOverrides?[agent] ?? RoomTeammateSetting()
    }

    /// The Team panel preview pick saved before overrides existed, if any. Read only.
    func legacyPreviewPick(_ agent: String, in id: UUID? = nil) -> RoomTeammateSetting? {
        guard let pick = (id.flatMap(savedConversation) ?? conversation).teamSettings?[agent], !pick.isDefault else { return nil }
        return pick
    }

    /// What this room would use for this teammate, and where each value comes from.
    func effectiveSetting(_ agent: String, in id: UUID? = nil) -> EffectiveTeammateSetting {
        TeammateDefaults.resolve(override: roomOverride(agent, in: id), app: appDefault(agent))
    }

    /// Sets (or with nil, removes) one room's override for one setting. No other room, no other
    /// setting and no app default changes. Eve and Hedy take none (set in their gateway).
    /// Nothing here disconnects a teammate or starts a new session.
    func setRoomOverride(_ value: String?, _ field: TeammateSettingField, for agent: String, in id: UUID? = nil) {
        guard value == nil || TeammateDefaults.accepts(agent, field), storageError == nil else { return }
        let roomID = id ?? conversation.id
        guard let room = savedConversation(roomID), !room.archived else { return }
        let next = TeammateDefaults.changing(room.teamOverrides?[agent], field, to: value)
        guard next != room.teamOverrides?[agent] else { return }
        updateConversation(roomID) { $0.teamOverrides = TeammateDefaults.storing(next, for: agent, in: $0.teamOverrides) }
        scheduleSave()
    }

    /// "Use app default": removes this room's override for one setting, or with nil, all three.
    func useAppDefault(_ field: TeammateSettingField?, for agent: String, in id: UUID? = nil) {
        guard let field else {
            for each in TeammateSettingField.allCases { setRoomOverride(nil, each, for: agent, in: id) }
            return
        }
        setRoomOverride(nil, field, for: agent, in: id)
    }

    /// Every unarchived room that has this teammate, with that room's own overrides.
    func roomsWith(_ agent: String) -> [(room: Conversation, override: RoomTeammateSetting)] {
        let rooms = conversations.map { $0.id == conversation.id ? conversation : $0 }
        return rooms.filter { room in
            !room.archived && !isBootstrapRoom(room) && participants(in: room, project: room.projectID.flatMap(savedProject)).contains(agent)
        }.map { ($0, $0.teamOverrides?[agent] ?? RoomTeammateSetting()) }
    }
}
