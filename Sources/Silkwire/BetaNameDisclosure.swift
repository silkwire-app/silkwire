import Foundation

// Beta setup: plain name disclosure (Jason, Nov 28). In this Beta, keeping the user's name
// from teammates ("Your introduction" not shared) is the path with known leaks, so nobody
// should rely on it believing it fully hides their name:
//   - setup has no sharing switch, only a plain line saying teammates and the providers behind
//     them see the name and the "A little about you" text (Beta intro disclosure, Nov 28: the
//     introduction is shared with the name); new libraries share them;
//   - Settings shows the switch only to a library that already keeps the name hidden, with a
//     line saying hiding isn't fully reliable;
//   - such a library answers a notice before anything connects (ConversationStore holds every
//     connection start until then), once per library. A saved choice never changes silently.

enum BetaNameDisclosure {
    /// Setup and Settings › About You, while the library shares (Beta intro disclosure, Nov 28):
    /// one sentence naming both things "Your introduction" sends, the name and "A little about you".
    static let sharingLine = "Your teammates (and the AI providers behind them) will see the name and the 'A little about you' text you enter in Silkwire."
    static let setupLine = sharingLine
    static let setupDetails = "Silkwire puts your name and your 'A little about you' text (Settings › About You) in what it sends your teammates, so the companies that run them receive them too. You can change both any time in Settings › About You."
    /// Setup, for a library that already keeps the name hidden (its choice is kept, never changed here).
    static let setupHiddenLine = "This library keeps your name and introduction from your teammates. Hiding them isn't fully reliable in this Beta version."
    static let setupHiddenDetails = "Your earlier choice is kept. You can change it in Settings › About You › Your introduction."
    /// Settings, under the switch (shown only while the library keeps the name hidden).
    static let settingsWarning = "Hiding your name and introduction isn't fully reliable in this Beta version."
    /// Settings, where the switch would be, for every library that shares the name, and under the
    /// switch while it is on: the same sentence as setup.
    static let settingsSharedLine = sharingLine

    static let noticeTitle = "Hiding your name and introduction isn't fully reliable in this Beta"
    static let noticeBody = "This library is set to keep your name and introduction from your teammates. In this Beta version that isn't fully reliable: your name and introduction can still reach your teammates and the AI providers behind them."
    static let noticeDetails = [
        "Nothing has connected yet: no teammate or provider has been contacted for this library.",
        "Continue records your answer for this library only, then connects your team. You won't be asked again here.",
        "Quit closes Silkwire without connecting or sending anything.",
        "Either way your setting stays as it is. You can change it in Settings › About You.",
    ]
    static let continueTitle = "Continue despite name exposure"
    static let quitTitle = "Quit"
    /// Status line while a connection waits for the answer.
    static let heldStatus = "Waiting for your answer about your name and introduction. Nothing has connected."

    private static func profileURL(_ aboutYou: URL) -> URL { aboutYou.appendingPathComponent("user-profile.json") }
    static func acknowledgmentURL(_ aboutYou: URL) -> URL { aboutYou.appendingPathComponent("beta-name-notice-acknowledged.json") }

    /// The library's saved sharing choice ("Your introduction" › Share with agents): nil when
    /// nothing is saved yet (a new library). A saved profile that can't be read counts as hidden,
    /// so the notice errs toward showing.
    static func savedSharing(_ aboutYou: URL) -> Bool? {
        let url = profileURL(aboutYou)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url), let profile = try? JSONDecoder().decode(UserProfile.self, from: data) else { return false }
        return profile.shareIntroduction
    }
    /// An existing library that keeps the name hidden.
    static func hidesName(_ aboutYou: URL) -> Bool { savedSharing(aboutYou) == false }
    static func acknowledged(_ aboutYou: URL) -> Bool { FileManager.default.fileExists(atPath: acknowledgmentURL(aboutYou).path) }
    /// True while this library must answer the notice before anything connects.
    static func needsNotice(_ aboutYou: URL) -> Bool { hidesName(aboutYou) && !acknowledged(aboutYou) }

    struct Acknowledgment: Codable, Equatable {
        var answer = BetaNameDisclosure.continueTitle
        var at: String
    }
    /// Records "Continue despite name exposure" for this library, once. An existing record is
    /// never rewritten. The sharing choice itself is not touched.
    static func acknowledge(_ aboutYou: URL, now: Date = Date()) throws {
        guard !acknowledged(aboutYou) else { return }
        try FileManager.default.createDirectory(at: aboutYou, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Acknowledgment(at: ISO8601DateFormatter().string(from: now))).write(to: acknowledgmentURL(aboutYou), options: .atomic)
    }
}
