import Foundation
import Combine

// Provider-state interface between CC1 (setup screens, the Add a teammate picker, the empty
// Teammates view) and CC2 (provider detection, sign-in, list membership). PROPOSED by CC1 on
// Dec 13 2026 (handoffs/cc1/onboarding-picker-1/PROVIDER-STATE-INTERFACE.md); AGREED with CC2 the
// same day with CC2's four changes (on-list states, install consent, OpenRouter's sheet, found notes).
// Shared file: a change here needs both sides to agree. Nothing in this file detects, signs in or
// adds anyone.

/// The four choices the picker offers. Raw values are the agent IDs the store already uses
/// (OpenRouter teammates have their own seat IDs; "openrouter" names the provider only).
enum SetupProvider: String, CaseIterable, Identifiable, Codable {
    case claude, chatGPT = "codex", grok, openRouter = "openrouter"
    var id: String { rawValue }
    /// The names people know. Tool names (Claude Code, Codex, Grok Build) appear only where needed.
    var familiarName: String {
        switch self {
        case .claude: return "Claude"
        case .chatGPT: return "ChatGPT"
        case .grok: return "Grok"
        case .openRouter: return "OpenRouter"
        }
    }
    /// The company, said once on the picker card.
    var maker: String {
        switch self {
        case .claude: return "Anthropic"
        case .chatGPT: return "OpenAI"
        case .grok: return "SpaceXSI"
        case .openRouter: return "Models from many companies"
        }
    }
    /// Where someone without an account starts. Shown A–Z by familiar name.
    var homepage: URL {
        switch self {
        case .claude: return URL(string: "https://claude.ai")!
        case .chatGPT: return URL(string: "https://chatgpt.com")!
        case .grok: return URL(string: "https://grok.com")!
        case .openRouter: return URL(string: "https://openrouter.ai")!
        }
    }
    /// The official tool, for the one place it has to be named (the Connect step's details).
    var tool: String? {
        switch self {
        case .claude: return "Claude Code"
        case .chatGPT: return "Codex"
        case .grok: return "Grok Build"
        case .openRouter: return nil
        }
    }
    init?(agent: String) {
        if let match = SetupProvider(rawValue: agent) { self = match } else { return nil }
    }
}

/// A teammate seat that finished connecting and is on the teammate list.
struct ProviderSeat: Equatable, Hashable, Codable {
    /// The seat that joins rooms: "claude", "codex", "grok", or an OpenRouter seat ID.
    let agent: String
    let name: String
}

/// What the provider layer says about one provider right now. The UI draws exactly this.
enum ProviderSetupState: Equatable {
    /// Still checking this Mac. Shown as neither found nor missing.
    case checking
    /// Nothing detected: no tool, no saved sign-in, no key. Never preselected.
    case notFound
    /// Detected (installed tool, saved sign-in or key) but not connected and not on the list.
    case found(note: String?)
    /// An install or sign-in is running. The provider layer's own progress words.
    case connecting(String)
    /// Waiting on the person (Grok's "signs you out of Grok in every app"). Continue or Cancel.
    case waitingOnYou(String)
    /// Didn't finish: cancelled, failed, couldn't check, other account type. Its own words.
    case problem(String)
    /// On the teammate list; the account isn't checked yet, or the check couldn't tell.
    case added([ProviderSeat])
    /// On the list, something missing. The provider layer's words ("Not installed", "Needs sign-in").
    case setupNeeded([ProviderSeat], String)
    /// On the list, worked here before, signed out now. The UI offers Reconnect, which calls `connect`.
    case reconnectNeeded([ProviderSeat])
    /// Connected and on the teammate list. OpenRouter can have several seats.
    case ready([ProviderSeat])

    /// The seats of anyone on the list (added, setup needed, reconnect needed, ready).
    var seats: [ProviderSeat] {
        switch self {
        case .added(let seats), .setupNeeded(let seats, _), .reconnectNeeded(let seats), .ready(let seats): return seats
        default: return []
        }
    }
    /// On the teammate list, whether or not it can work right now.
    var isOnList: Bool { !seats.isEmpty }
    /// Connected: the only state that counts as ready to chat.
    var isReady: Bool { if case .ready(let seats) = self { return !seats.isEmpty }; return false }
    /// The seats that are ready to chat (empty unless `.ready`).
    var readySeats: [ProviderSeat] { isReady ? seats : [] }
    var isFound: Bool { if case .found = self { return true }; return false }
    var isBusy: Bool {
        switch self {
        case .checking, .connecting, .waitingOnYou: return true
        default: return false
        }
    }
}

/// The provider layer, as the setup window and the picker see it. CC2 owns the real one.
@MainActor protocol ProviderSetupSource: AnyObject {
    /// Fires whenever any state changes, so views redraw.
    var changed: AnyPublisher<Void, Never> { get }
    func state(_ provider: SetupProvider) -> ProviderSetupState
    /// Read-only detection. Safe when setup appears: no browser, no install, no sign-in, no writes.
    func detect()
    /// Starts the provider layer's own flow: sign-in, or install consent first when the tool is
    /// missing (see `installConsent`). On success the teammate is on the list and the state is `.ready`.
    /// OpenRouter: does nothing. The UI presents `OpenRouterSetupView` itself; after Save the
    /// source reports `.ready([seat])`.
    func connect(_ provider: SetupProvider)
    func cancel(_ provider: SetupProvider)
    /// The person chose Continue at a `.waitingOnYou` warning.
    func continueChoice(_ provider: SetupProvider)
    /// Everyone on the teammate list (any provider, OpenClaw included), signed-out ones too.
    /// Empty → the empty Teammates view.
    var listMembers: [String] { get }
    /// Silkwire's install consent, raised by `connect` for a missing official tool. The UI presents
    /// the existing `InstallConsentView` while this is non-nil.
    var installConsent: ConnectorInstallPlan? { get }
    func confirmInstall()
    func declineInstall()
}
