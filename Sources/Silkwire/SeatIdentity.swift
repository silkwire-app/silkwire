import Foundation

// First-day tidy (Nov 27): names people see come from the person's profile and each seat's
// display name, never from Jason's own setup. Stable IDs never change:
//   - the user's messages keep the internal author `ReplyScroll.userAuthor` (older rooms use it);
//   - a seat keeps its ID (`claude`, `codex`, `eve`, `grok`, a remote seat's agent);
//   - a renamed seat keeps every earlier name as an alias, so older messages stay its own.

/// A Claude or Codex seat's own name, set by the person (Settings › Teammates). Missing means
/// the seat was never renamed and keeps its provider's name, so existing libraries read as before.
struct SeatNamePreference: Codable, Equatable {
    var name: String
    var authorAliases: [String] = []
}

/// Library-scoped snapshot, following LocalOpenClawSeat and GrokSeat.
enum SeatNames {
    static let renamable = ["claude", "codex"]
    static let defaults = ["claude": "Claude", "codex": "Codex"]
    private static let lock = NSLock()
    private static var preferences: [String: SeatNamePreference] = [:]
    static func activate(_ value: [String: SeatNamePreference]?) {
        lock.lock(); preferences = value ?? [:]; lock.unlock()
        // Update holds saved by older builds name their seat by these names too.
        UpdateBlockerCheck.seatName = seatDisplayName
    }
    static func name(_ agent: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return preferences[agent]?.name ?? defaults[agent] ?? agent
    }
    /// Every name this seat has written under: its provider's name, earlier names and the current one.
    static func aliases(_ agent: String) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        var all = Set(preferences[agent]?.authorAliases ?? [])
        if let base = defaults[agent] { all.insert(base) }
        if let current = preferences[agent]?.name { all.insert(current) }
        return all
    }
}

/// The person using Silkwire, as their profile names them. Their messages keep the internal
/// author ID; only what people and teammates read changes.
enum UserIdentity {
    static var author: String { ReplyScroll.userAuthor }
    private static let lock = NSLock()
    private static var cache: (path: String, name: String, shared: String, sharing: Bool)?
    private static func read() -> (name: String, shared: String, sharing: Bool) {
        let path = AgentBriefing.profileURL.path
        lock.lock()
        if let cache, cache.path == path { lock.unlock(); return (cache.name, cache.shared, cache.sharing) }
        lock.unlock()
        let profile = AgentBriefing.loadProfile()
        let value = (name: profile.preferredName.trimmingCharacters(in: .whitespacesAndNewlines), shared: profile.sharedName ?? "", sharing: profile.shareIntroduction)
        lock.lock(); cache = (path, value.name, value.shared, value.sharing); lock.unlock()
        return value
    }
    /// The profile's preferred name, trimmed; empty when there is none. On-screen use only:
    /// teammates are told it only through `sharedName`.
    static var name: String { read().name }
    /// The name teammates may be told: only when it is shared (About You › Your introduction; in
    /// this Beta, setup shares it for every new library). Empty otherwise.
    static var sharedName: String { read().shared }
    /// The sharing choice itself (About You › Your introduction), whether or not a name is set.
    static var sharesName: Bool { read().sharing }
    /// What Silkwire calls the user in labels it adds for a teammate when the name isn't shared.
    static let unsharedLabel = "the user"
    /// Called whenever the profile is saved, so the next read is fresh.
    static func invalidate() { lock.lock(); cache = nil; lock.unlock() }
    /// On screen: the name, or "You".
    static var display: String { name.isEmpty ? "You" : name }
    /// In text a teammate reads: the shared name, or "the user" (unnamed, or name sharing off).
    static var prompt: String { sharedName.isEmpty ? unsharedLabel : sharedName }
    /// "John's", or "the user's". `curly` keeps the typographic apostrophe a string already used.
    static func possessive(curly: Bool = false) -> String { prompt + (curly ? "’s" : "'s") }
    /// On screen, possessive: "John’s" or "Your" (sentence start) / "your" (mid-sentence).
    static var displayPossessive: String { name.isEmpty ? "Your" : name + "’s" }
    static var displayPossessiveInline: String { name.isEmpty ? "your" : name + "’s" }
    /// On screen, as a subject with its verb: "John confirms" / "You confirm".
    static func displaySubject(_ verb: String, plain: String) -> String { name.isEmpty ? "You " + plain : name + " " + verb }
    /// Sentence start: "John" or "The user".
    static var promptCapitalized: String { sharedName.isEmpty ? "The user" : sharedName }
    /// Replaces the user's internal author ID in text written for a teammate (Jason's library reads as before).
    static func promptText(_ text: String) -> String {
        prompt == author ? text : text.replacingOccurrences(of: author, with: prompt)
    }
}

/// Who wrote a stored message, across renames.
enum TeammateAuthors {
    /// The seat ID used for the user's own colors and labels.
    static let userSeat = "user"
    /// The seat that wrote `author`: `user` for the person, a seat ID for a teammate, nil otherwise
    /// (Silkwire, Builder, background results).
    static func seat(for author: String) -> String? {
        if author == ReplyScroll.userAuthor { return userSeat }
        return agent(for: author)
    }
    /// Teammate seats only.
    static func agent(for author: String) -> String? {
        // An OpenRouter one-on-one reply is stored under the teammate's seat ID.
        if OpenRouterSeat.owns(author), OpenRouterSeats.seat(author) != nil { return author }
        if GrokSeat.current.created && GrokSeat.authorAliases.contains(author) { return "grok" }
        for agent in SeatNames.renamable where SeatNames.aliases(agent).contains(author) { return agent }
        if let remote = RemoteOpenClawCatalog.records.first(where: { $0.name == author }) { return remote.agent }
        if LocalOpenClawSeat.authorAliases.contains(author) { return "eve" }
        if let current = names.first(where: { $0.value == author })?.key { return current }
        // An OpenRouter teammate's earlier name (teammate-names-1): its older room messages.
        return OpenRouterSeats.all.first { $0.authorAliases?.contains(author) == true }?.agent
    }
    /// Every name a teammate has written under in this library: current names and aliases.
    static var all: Set<String> {
        var set = Set(names.values).union(LocalOpenClawSeat.authorAliases).union(GrokSeat.authorAliases).union(OpenRouterSeats.all.flatMap { $0.authorAliases ?? [] })
        for agent in SeatNames.renamable { set.formUnion(SeatNames.aliases(agent)) }
        return set
    }
    /// What a stored author reads as on screen: the profile name for the user, the seat's
    /// current name for a teammate (an older "Claude" message shows "Steve" once renamed).
    static func label(_ author: String) -> String {
        if author == ReplyScroll.userAuthor { return UserIdentity.display }
        if let agent = agent(for: author), let name = names[agent] { return name }
        return author
    }
    /// A Workbench actor (a seat ID, or the user's internal author ID) as people read it.
    static func actorLabel(_ actor: String) -> String {
        actor == ReplyScroll.userAuthor ? UserIdentity.display : names[actor] ?? label(actor)
    }
    /// The same for text a teammate reads (the user is "the user" when unnamed, not "You").
    static func promptLabel(_ author: String) -> String {
        author == ReplyScroll.userAuthor ? UserIdentity.prompt : label(author)
    }
}

/// Who asked a question, for routing Jason's answer (teammate-names-1, round 3, Beta 15).
/// A question is stored under its asker's display name, and a library saved before Beta 15 may
/// hold two teammates with one name. An answer goes only where Silkwire knows the asker: by the
/// permanent teammate ID recorded when it was asked, or by a name exactly one teammate has ever
/// had. Otherwise it is never routed on a guess.
enum AskAskers {
    /// The shared name check's comparison: trimmed, case-insensitive.
    static func key(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    /// Every name each teammate answers to: its current name and the names it had before.
    static func namesBySeat() -> [String: Set<String>] {
        var all: [String: Set<String>] = names.mapValues { [$0] }
        for agent in SeatNames.renamable { all[agent, default: []].formUnion(SeatNames.aliases(agent)) }
        all["eve", default: []].formUnion(LocalOpenClawSeat.authorAliases)
        if GrokSeat.current.created { all["grok", default: []].formUnion(GrokSeat.authorAliases) }
        for seat in OpenRouterSeats.all { all[seat.agent, default: []].formUnion(seat.authorAliases ?? []) }
        return all
    }
    /// The teammates `author` could mean, by seat ID. A seat ID itself (an OpenRouter one-on-one
    /// reply is stored under it) is that teammate only.
    static func candidates(_ author: String) -> [String] {
        if OpenRouterSeat.owns(author), OpenRouterSeats.seat(author) != nil { return [author] }
        let wanted = key(author)
        guard !wanted.isEmpty else { return [] }
        return namesBySeat().filter { $0.value.contains { key($0) == wanted } }.map(\.key).sorted()
    }
    /// Names (as `key`) more than one teammate answers to right now.
    static func sharedNow() -> Set<String> {
        var holders: [String: Set<String>] = [:]
        for (agent, all) in namesBySeat() { for name in all where !key(name).isEmpty { holders[key(name), default: []].insert(agent) } }
        return Set(holders.filter { $0.value.count > 1 }.keys)
    }
    /// True when Silkwire can't tell which teammate asked: no recorded teammate ID, and the
    /// asker's name matches more than one teammate now (current or earlier names) or was
    /// recorded as shared in this library (`sharedEver`, by `key`). Renaming one of them later
    /// never settles it: their earlier names still count.
    static func unclear(author: String, askerID: String?, sharedEver: [String]) -> Bool {
        if askerID != nil { return false }
        return candidates(author).count > 1 || sharedEver.contains(key(author))
    }
    /// The plain note on a kept answer.
    static func note(_ author: String) -> String {
        "Silkwire can't tell which teammate called \(author) asked this, so your answer wasn't sent. It's kept in your draft: choose who gets it, or edit it and send it as an ordinary message."
    }
}

/// A seat's current display name by seat ID, for scopes where a local `names` shadows the global.
func seatDisplayName(_ agent: String) -> String? { names[agent] }
