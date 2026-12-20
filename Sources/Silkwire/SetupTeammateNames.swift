import Foundation

// Setup's "What would you like to call your teammate?" (teammate-names-1, Dec 14).
//
// Each Connect card has one optional name field, filled with the product's name. What the person
// types is kept with setup's progress (Setup/setup-state.json) by teammate ID: "claude", "codex",
// "grok", or an OpenRouter teammate's own seat ID. Until that teammate is on the list the name is
// only a draft, because Silkwire's saved name for Claude or ChatGPT itself counts as "added"
// (ConversationStore.isTeammateAdded): saving it before sign-in would put them on the list. Once
// they are on the list, setup gives the name with Settings' own rename, so the seat ID, chats,
// permissions, routing and account never change; only the name does, and the earlier name stays
// an alias, as in Settings. The draft is then dropped: from there on Silkwire's saved name is the
// one truth, so a later rename in Settings is never overwritten by setup.
//
// An OpenRouter teammate gets its seat ID only when OpenRouter's own sheet saves it, so the card's
// name for a teammate not made yet is kept apart (`SetupState.newOpenRouterName`) and handed to
// that sheet's name field. It never names the provider.

enum SetupNames {
    /// The product name a card starts with ("ChatGPT", not the tool's "Codex").
    static func productName(_ agent: String) -> String {
        if OpenRouterSeat.owns(agent) || agent == SetupProvider.openRouter.rawValue { return SetupProvider.openRouter.familiarName }
        return SetupProvider(agent: agent)?.familiarName ?? agent
    }

    /// What a blank field means. Claude, ChatGPT and Grok: the product's name. ChatGPT follows
    /// `addTeammates`: when someone else already uses "ChatGPT" it keeps its earlier "Codex". An
    /// OpenRouter teammate already has the name OpenRouter's sheet saved for it, so blank keeps that.
    @MainActor static func defaultName(_ agent: String, store: ConversationStore) -> String {
        if let seat = store.preferences.openRouterSeats?.first(where: { $0.agent == agent }) { return seat.name }
        if agent == "codex", !ConversationStore.seatNameAvailable(productName(agent), for: agent) { return SeatNames.defaults[agent] ?? agent }
        return productName(agent)
    }

    /// The name Silkwire has for this teammate now: its saved name once it is on the list, the
    /// product's name before that.
    @MainActor static func current(_ agent: String, store: ConversationStore) -> String {
        if let seat = store.preferences.openRouterSeats?.first(where: { $0.agent == agent }) { return seat.name }
        guard store.isTeammateAdded(agent) else { return defaultName(agent, store: store) }
        return names[agent] ?? productName(agent)
    }

    /// A field's verdict: the name it will give, or why it can't.
    struct Verdict: Equatable {
        var name: String
        var problem: String?
    }
    static let tooLong = ConversationStore.SeatNameCheck.tooLong.problem!
    static let lineBreak = ConversationStore.SeatNameCheck.lineBreak.problem!
    static let sameAsOther = "Another teammate here is called that. Choose another name."
    static let fixFirst = "Choose a different teammate name to continue"
    static let couldNotSave = "Couldn't give a teammate their name right now. Your choice is kept; try again."
    static let question = "What would you like to call your teammate?"
    /// "Keep ChatGPT or choose your own name. You can change it anytime."
    static func hint(_ name: String) -> String { "Keep \(name) or choose your own name. You can change it anytime." }

    /// The one name check every teammate uses (ConversationStore.checkSeatName: every provider,
    /// OpenRouter included, teammate-names-1 round 2), plus the same "no one else's name" rule
    /// applied to the names the other cards are about to give (`others`, by seat ID). The store
    /// checks again where each name is saved, so this only lets the field say why early.
    @MainActor static func verdict(_ raw: String, agent: String, fallback: String, others: [String: String]) -> Verdict {
        let blank = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let typed = blank ? fallback : raw
        // OpenRouter's not-yet-made teammate ("openrouter") has no seat ID: every saved teammate counts.
        let saved = OpenRouterSeats.seat(agent)
        // A teammate keeping the name it already has (even one saved before Beta 15) is never refused.
        if let saved, saved.name == typed { return Verdict(name: typed) }
        switch ConversationStore.checkSeatName(typed, for: agent) {
        case .ok(let clean):
            if others.contains(where: { $0.key != agent && $0.value.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(clean) == .orderedSame }) {
                return Verdict(name: fallback, problem: sameAsOther)
            }
            return Verdict(name: clean)
        case .empty: return Verdict(name: fallback)
        case let refused: return Verdict(name: fallback, problem: refused.problem)
        }
    }
}

extension ConversationStore {
    /// Gives a teammate who is on the list the name chosen on setup's card, by seat ID, with the
    /// same rename Settings uses (Claude, ChatGPT, Grok) or OpenRouter's own save. True when the
    /// teammate now has that name. False (and nothing changed) when they aren't on the list yet,
    /// a room is busy, the name is refused or it couldn't be saved.
    @discardableResult func applySetupName(_ name: String, to agent: String) -> Bool {
        if OpenRouterSeat.owns(agent) {
            guard var seat = preferences.openRouterSeats?.first(where: { $0.agent == agent }) else { return false }
            if seat.name == name { return true }
            // saveOpenRouterSeat runs the shared name check where the name is saved.
            guard everyRoomIdle else { return false }
            seat.name = name
            do { try saveOpenRouterSeat(seat, createRoom: false) } catch { return false }
            objectWillChange.send()
            return true
        }
        if agent == "grok" {
            guard preferences.grok.created else { return false }
            return preferences.grok.name == name || renameGrokTeammate(name)
        }
        guard SeatNames.renamable.contains(agent), isTeammateAdded(agent) else { return false }
        return SeatNames.name(agent) == name || renameTeammate(agent, to: name)
    }
}
