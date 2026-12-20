import SwiftUI

/// Plain words for status in Settings › Teammates.
enum TeammateStatusCopy {
    static func account(_ status: ConnectorStatus) -> String {
        switch status {
        case .missing: return "Not installed on this Mac"
        case .notChecked: return "Installed · account not checked"
        case .signedOut: return "Signed out"
        case .confirmed: return "Signed in"
        case .unavailable: return "Couldn't check the account"
        case .unsupportedAccount: return "Different account type · no API fallback"
        }
    }

    /// One room's line under "Rooms with <name>": what it follows, what it changed. Settings set
    /// in a teammate's gateway (an OpenClaw teammate's model) are left out: no room follows an
    /// app default for them.
    static func room(_ override: RoomTeammateSetting, catalog: [ConnectionModel], agent: String = "claude") -> String {
        let own = TeammateSettingField.allCases.filter { override[$0] != nil }
        if own.isEmpty { return "Follows the app default" }
        let changed = own.map { field in "\(field.title.lowercased()) \(TeammateDefaults.valueLabel(override[field], field, catalog: catalog))" }
        let follows = TeammateSettingField.allCases.filter { override[$0] == nil && TeammateDefaults.accepts(agent, $0) }
        return "This room sets " + changed.joined(separator: ", ") + (follows.isEmpty ? "" : "; follows the app default for " + follows.map { $0.title.lowercased() }.joined(separator: " and "))
    }
}

/// Model, effort and speed. A gateway teammate gets the gateway sentence and no control.
/// Speed's empty choice is Standard. Effort's empty choice is the provider default.
struct TeammateChoicePickers: View {
    let agent: String
    let name: String
    let choices: TeamSettingsCatalog.Choices
    let value: RoomTeammateSetting
    let set: (TeammateSettingField, String?) -> Void
    /// Settings talks about every room. The Team panel talks about this room.
    var sessionNote: String = TeammateDefaults.sentOnNextMessage

    var body: some View {
        if TeamSettingsCatalog.isOpenClaw(agent) {
            Text("Model, effort and speed: \(TeamSettingsCatalog.gatewayNote(name: name)).")
                .font(.system(size: 14.5)).foregroundStyle(SettingsInk.ink2)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 14) {
                    column("Model", .model)
                    column("Effort", .effort)
                    if agent != "grok" { column("Speed", .speed) }
                }
                if choices.models.isEmpty, value.model == nil {
                    Text("Model list not reported.").font(.system(size: 13)).foregroundStyle(SettingsInk.ink2)
                }
                if agent != "grok", TeamSettingsCatalog.offeredSpeeds(agent: agent, setting: value, choices: choices).contains("fast") {
                    Text("Fast uses your plan faster.").font(.system(size: 13)).foregroundStyle(SettingsInk.ink2)
                }
                Text(sessionNote).font(.system(size: 13)).foregroundStyle(SettingsInk.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func column(_ title: String, _ field: TeammateSettingField) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 13.5)).foregroundStyle(SettingsInk.ink2)
            control(field)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func control(_ field: TeammateSettingField) -> some View {
        switch field {
        case .model:
            if choices.models.isEmpty, value.model == nil {
                Text("Not reported").font(.system(size: 14.5)).foregroundStyle(SettingsInk.ink2)
            } else {
                menu(field, empty: TeamSettingsCatalog.defaultLabel(agent), options: choices.models.map { ($0.id, $0.name) }, saved: value.model)
            }
        case .effort:
            let levels = TeamSettingsCatalog.efforts(for: value, choices: choices)
            if levels.isEmpty, value.effort == nil {
                Text("Effort levels not reported").font(.system(size: 14.5)).foregroundStyle(SettingsInk.ink2)
            } else {
                menu(field, empty: TeamSettingsCatalog.defaultLabel(agent), options: levels.map { ($0, TeamSettingsCatalog.label($0, agent: agent)) }, saved: value.effort)
            }
        case .speed:
            let speeds = TeamSettingsCatalog.offeredSpeeds(agent: agent, setting: value, choices: choices)
            if !speeds.contains("fast") {
                Text("Standard").font(.system(size: 14.5))
            } else {
                menu(field, empty: "Standard", options: [("fast", "Fast")], saved: value.speed)
            }
        }
    }

    private func menu(_ field: TeammateSettingField, empty: String, options: [(String, String)], saved: String?) -> some View {
        Picker(field.title, selection: binding(field)) {
            Text(empty).tag("")
            ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
            if let saved, !options.contains(where: { $0.0 == saved }) {
                Text("\(TeamSettingsCatalog.label(saved, agent: agent)) (not offered)").tag(saved)
            }
        }.labelsHidden().frame(maxWidth: 260)
    }

    /// "" stores nil. Changing the model drops an effort or speed the new model can't send.
    private func binding(_ field: TeammateSettingField) -> Binding<String> {
        Binding(get: { value[field] ?? "" }, set: { raw in
            let next = raw.isEmpty ? nil : raw
            if field == .model {
                let chosen = TeamSettingsCatalog.choosing(model: next, from: value, choices: choices, agent: agent)
                set(.model, chosen.model)
                if chosen.effort != value.effort { set(.effort, chosen.effort) }
                if chosen.speed != value.speed { set(.speed, chosen.speed) }
            } else {
                set(field, next)
            }
        })
    }
}

/// App default model, effort and speed for one teammate (Settings › Teammates). Only reported
/// models are offered; a room's own choices stay in its Team panel and are never changed here.
struct TeammateAppDefaultsCard: View {
    @ObservedObject var store: ConversationStore
    let agent: String
    private var name: String { names[agent] ?? agent }
    private var detail: ConnectionDetail? { store.connectionDetails.first { $0.agent == agent } }
    private var choices: TeamSettingsCatalog.Choices { TeamSettingsCatalog.choices(for: agent, detail: detail) }
    private var value: RoomTeammateSetting { store.appDefault(agent) }
    private var catalog: [ConnectionModel] { detail?.models ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("App default").font(.headline)
                Spacer()
                Label("Every room, unless a room changes it", systemImage: "square.grid.2x2").font(.callout).foregroundStyle(.secondary)
            }
            TeammateChoicePickers(agent: agent, name: name, choices: choices, value: value, sessionNote: TeammateDefaults.sentOnNextMessageEverywhere) { field, raw in
                guard store.setAppDefault(raw, field, for: agent) else { return }
            }
            rooms
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(SilkwireTheme.wash(0.025), in: RoundedRectangle(cornerRadius: 10))
        .disabled(store.storageError != nil)
        .accessibilityIdentifier("teammates.defaults.\(agent)")
    }

    @ViewBuilder private var rooms: some View {
        let list = store.roomsWith(agent)
        VStack(alignment: .leading, spacing: 6) {
            Text(list.isEmpty ? "\(name) isn't in any room yet." : "Rooms with \(name)").font(.callout.weight(.medium))
            ForEach(list, id: \.room.id) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.room.title).fontWeight(.medium)
                    Text(TeammateStatusCopy.room(item.override, catalog: catalog, agent: agent)).font(.callout).foregroundStyle(.secondary)
                    if let pick = item.room.teamSettings?[agent], !pick.isDefault {
                        Text("Earlier preview pick kept as saved, not in effect: \(TeammateDefaults.summary(pick, catalog: catalog))").font(.callout).foregroundStyle(.secondary)
                    }
                }.accessibilityElement(children: .combine)
            }
            if !list.isEmpty {
                Text("To change one room, open that room's Team panel. Nothing here changes a room's own choices.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(.top, 4)
    }
}
