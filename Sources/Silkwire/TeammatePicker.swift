import SwiftUI

// The one Add a teammate picker (onboarding-picker-1, Dec 13 2026): the same cards in first-run
// setup and in Settings › Teammates. Claude, ChatGPT, Grok and OpenRouter, by the names people
// know. Each card shows what the provider layer reports (ProviderSetupState), nothing more.

enum TeammatePickerRules {
    enum Context { case setup, teammates }

    /// Setup starts with what was found (or is already on the list) picked. Teammates starts empty.
    /// Nothing found means nothing picked, never a dead end: every card can still be picked.
    static func preselected(_ states: [SetupProvider: ProviderSetupState], context: Context) -> Set<SetupProvider> {
        guard context == .setup else { return [] }
        return Set(states.filter { $0.value.isFound || $0.value.isOnList }.keys)
    }

    /// "Don't have an account yet?" links, A–Z by the name people know.
    static var accountLinks: [SetupProvider] { SetupProvider.allCases.sorted { $0.familiarName < $1.familiarName } }
    static let noAccountTitle = "Don't have an account yet?"

    static func badge(_ provider: SetupProvider, _ state: ProviderSetupState) -> SetupBadge {
        switch state {
        case .ready: return SetupBadge(text: "Ready", ready: true)
        case .added: return SetupBadge(text: "On your team", ready: false)
        case .setupNeeded(_, let words): return SetupBadge(text: words.isEmpty ? "Needs setup" : words, ready: false)
        case .reconnectNeeded: return SetupBadge(text: "Reconnect needed", ready: false)
        case .found: return SetupBadge(text: "Found on this Mac", ready: false)
        case .checking: return SetupBadge(text: "Checking", ready: false)
        case .notFound: return SetupBadge(text: provider == .openRouter ? "Add with an API key" : "Not found on this Mac", ready: false)
        case .connecting: return SetupBadge(text: "Connecting", ready: false)
        case .waitingOnYou: return SetupBadge(text: "Waiting on you", ready: false)
        case .problem: return SetupBadge(text: "Needs attention", ready: false)
        }
    }

    /// Beta 16, Settings › Add a teammate: a company already on the team that can't take another
    /// teammate, by the name its teammate was given ("Trace"). Claude, ChatGPT and Grok have one
    /// seat each; OpenRouter can always add another, so it's never listed here.
    static func onTeam(_ states: [SetupProvider: ProviderSetupState]) -> [SetupProvider: String] {
        var taken: [SetupProvider: String] = [:]
        for (provider, state) in states where provider != .openRouter {
            if let seat = state.seats.first { taken[provider] = seat.name }
        }
        return taken
    }
    static func alreadyOnTeam(_ name: String) -> String { "\(name) is already on your team" }

    /// The card the picker draws: the provider's familiar name and its company.
    static func card(_ provider: SetupProvider) -> SetupTeammate {
        SetupTeammate(id: provider.rawValue, name: provider.familiarName, maker: provider.maker)
    }
}

/// The cards. In setup several can be picked; from Teammates one at a time (`single`).
struct TeammatePicker: View {
    let states: [SetupProvider: ProviderSetupState]
    @Binding var selection: Set<SetupProvider>
    var single = false
    /// Companies already on the team that can't take another teammate (Add a teammate only; setup
    /// passes none). Their cards say so by name and can't be clicked.
    var onTeam: [SetupProvider: String] = [:]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10, alignment: .top), GridItem(.flexible(), spacing: 10, alignment: .top)], alignment: .leading, spacing: 10) {
                ForEach(SetupProvider.allCases) { provider in
                    if let name = onTeam[provider] {
                        SetupPickCard(teammate: TeammatePickerRules.card(provider), selected: false,
                                      badge: SetupBadge(text: TeammatePickerRules.alreadyOnTeam(name), ready: false), action: nil)
                            .accessibilityLabel("\(provider.familiarName), \(provider.maker). \(TeammatePickerRules.alreadyOnTeam(name)).")
                            .accessibilityIdentifier("teammatePicker." + provider.rawValue)
                    } else {
                        SetupPickCard(teammate: TeammatePickerRules.card(provider), selected: selection.contains(provider),
                                      badge: TeammatePickerRules.badge(provider, states[provider] ?? .checking)) { toggle(provider) }
                            .accessibilityIdentifier("teammatePicker." + provider.rawValue)
                    }
                }
            }
            TeammateAccountLinks()
        }
    }
    private func toggle(_ provider: SetupProvider) {
        if selection.contains(provider) { selection.remove(provider) }
        else if single { selection = [provider] }
        else { selection.insert(provider) }
    }
}

/// "Don't have an account yet?" and each provider's homepage, A–Z, on one line. The links move
/// under the question only when the width is too tight for one line.
struct TeammateAccountLinks: View {
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 14) { title; links }
            VStack(alignment: .leading, spacing: 6) { title; links }
        }
    }
    private var title: some View {
        Text(TeammatePickerRules.noAccountTitle).font(.system(size: 12.5, weight: .medium)).foregroundStyle(SetupColors.text2).fixedSize()
    }
    private var links: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            ForEach(TeammatePickerRules.accountLinks) { provider in
                Link(provider.familiarName + " ↗", destination: provider.homepage).font(.system(size: 12.5)).linkCursor().fixedSize()
                    .accessibilityLabel("\(provider.familiarName) website")
            }
        }
    }
}

/// Settings › Teammates with nobody on the list yet: one clear way forward.
struct TeammatesEmptyView: View {
    var add: () -> Void
    /// Only when nobody is on the list. A search or the attention filter with no match keeps its own line.
    static func shows(listMembers: [String], query: String, attentionOnly: Bool) -> Bool {
        listMembers.isEmpty && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !attentionOnly
    }
    /// Who is on the list. Membership does not require a scan.
    @MainActor static func listMembers(_ store: ConversationStore) -> [String] {
        StoreProviderSetupSource(store: store).listMembers
    }
    var body: some View {
        VStack(spacing: 14) {
            Text("No teammates yet").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text("Choose an app or account to connect your first teammate.")
                .font(.system(size: 14.5)).foregroundStyle(SettingsInk.ink2).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 440)
            Button("Add a teammate", action: add).buttonStyle(AddTeammateFilledButtonStyle(large: true)).frame(width: 220)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("teammates.empty.add")
        }
        .padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("teammates.empty")
    }
}
