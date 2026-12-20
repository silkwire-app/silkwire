import Foundation
import Combine

/// Account sign-in from first-run setup. It reuses `NativeProviderSetup` (the same
/// official-tool sign-in Connections uses) and the store's existing account readings
/// (`connectionDetails`, read through `ConnectionDetail.connectorStatus`, and
/// `ProviderPaths.discover` before any reading). Nothing here sends a message, joins a
/// room, or saves sign-in state: "Signed in" is always re-derived from a fresh check,
/// never from a teammate being picked or a browser being opened.
///
/// "Signed in" means the official tool confirmed the expected account type (a
/// Claude.ai or ChatGPT sign-in). It says nothing about whether the plan includes
/// Claude Code or Codex; the provider decides that, and it shows when the teammate
/// connects or works.
enum SetupAccountStatus: Equatable {
    /// Connector `.notChecked`: the official tool is here, no reading yet, none running.
    case notChecked
    /// Silkwire is reading existing sign-ins (Connections' own check).
    case checking
    /// Connector `.missing`: the official tool isn't on this Mac.
    case notInstalled
    /// Connector `.signedOut`: the official tool explicitly said no one is signed in.
    case signedOut
    /// The official tool is checking or waiting for the browser. Its own progress text.
    case signingIn(String)
    /// grok-parity-1 fix: Grok has a saved sign-in it won't accept, and signing in again would sign
    /// Grok out everywhere on this Mac. The warning, waiting on Continue or Cancel. Nothing changed yet.
    case replaceWarning(String)
    /// Connector `.confirmed`, or confirmed by the official tool during sign-in.
    case signedIn
    /// Connector `.unavailable`: the check couldn't tell. Not evidence of signed out.
    case checkUnavailable
    /// Connector `.unsupportedAccount`: an API-key account. Silkwire doesn't use those.
    case unsupportedAccount
    case cancelled
    case failed(String)
    /// The sign-in tool refused to start here (for example a private test build).
    case signInUnavailable(String)

    init(_ connector: ConnectorStatus) {
        switch connector {
        case .missing: self = .notInstalled
        case .notChecked: self = .notChecked
        case .signedOut: self = .signedOut
        case .confirmed: self = .signedIn
        case .unavailable: self = .checkUnavailable
        case .unsupportedAccount: self = .unsupportedAccount
        }
    }

    var isConnected: Bool { self == .signedIn }
    var isBusy: Bool {
        if case .signingIn = self { return true }
        if case .replaceWarning = self { return true }
        return self == .checking
    }
    var canSignIn: Bool {
        switch self {
        case .notChecked, .signedOut, .checkUnavailable, .unsupportedAccount, .cancelled, .failed, .signInUnavailable: return true
        default: return false
        }
    }
    var isRetry: Bool { switch self { case .cancelled, .failed, .signInUnavailable: return true; default: return false } }
}

/// One sign-in tool. `NativeProviderSetup` is the real one; tests use fakes.
@MainActor protocol SetupSignInConnector: AnyObject {
    /// Starts sign-in. Returns false if it didn't start (with the tool's reason).
    /// `progress` gets the tool's own status text; `ended` fires once when it stops:
    /// `.confirmed` only after the tool confirmed the expected account type.
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String)
    func cancel()
    /// grok-parity-1 fix: the tool is waiting on the person's Continue/Cancel (Grok's warning).
    var awaitingChoice: Bool { get }
    /// Continue at that warning.
    func continueSignIn()
    /// What the tool said when it was cancelled ("" when it has nothing to add).
    var cancelNote: String { get }
}
extension SetupSignInConnector {
    var awaitingChoice: Bool { false }
    func continueSignIn() {}
    var cancelNote: String { "" }
}
enum SetupSignInEnd: Equatable { case confirmed, notConfirmed(String) }

/// Adapter over the existing `NativeProviderSetup`. The class itself is unchanged:
/// it reports success through `completed`, and every other ending by clearing
/// `agent` and leaving a sanitized `message`.
@MainActor final class NativeSetupSignIn: SetupSignInConnector {
    private(set) var setup: NativeProviderSetup
    /// Makes a fresh sign-in tool for each sign-in, so a command installed after
    /// setup opened (Install for me) is found. Nil when a test supplies one tool.
    private let make: (@MainActor () -> NativeProviderSetup)?
    private var watch: AnyCancellable?
    private var attempt = UUID()
    private var confirmed: UUID?
    private var onProgress: ((String) -> Void)?
    private var onEnded: ((SetupSignInEnd) -> Void)?
    init(_ setup: NativeProviderSetup) { self.setup = setup; make = nil }
    init(make: @escaping @MainActor () -> NativeProviderSetup) { self.make = make; setup = make() }
    convenience init() { self.init(make: { NativeProviderSetup() }) }
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) {
        stopWatching()
        let id = UUID(); attempt = id
        // Connections has its own sign-in; this one only refuses if it's shared and busy.
        guard setup.agent == nil else { return (false, "Another sign-in is still running. Finish or cancel it, then try again.") }
        if let make { setup = make() }
        setup.signIn(provider) { [weak self] in self?.confirmed = id }
        guard setup.agent == provider else { return (false, setup.message) }
        onProgress = progress; onEnded = ended
        progress(setup.message)
        // @Published fires before the value is stored, and `finish` clears `agent`
        // before it sets the final `message` and calls `completed`, so settle on the
        // next main-actor turn, when all three are in place.
        watch = setup.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.settle(id, provider) }
        }
        return (true, "")
    }
    private func settle(_ id: UUID, _ provider: String) {
        guard attempt == id, watch != nil else { return }
        if setup.agent == provider { onProgress?(setup.message); return }
        let ended = onEnded, success = confirmed == id, text = setup.message
        stopWatching()
        ended?(success ? .confirmed : .notConfirmed(text))
    }
    private func stopWatching() { watch = nil; onProgress = nil; onEnded = nil }
    func cancel() { attempt = UUID(); stopWatching(); setup.cancel() }
    var awaitingChoice: Bool { setup.grokChoice }
    func continueSignIn() { setup.continueGrokSignIn() }
    /// Grok's cancel words depend on how far it got (kept, nothing changed, or signed out).
    var cancelNote: String { setup.agent == nil ? setup.message : "" }
}

@MainActor final class SetupAccounts: ObservableObject {
    /// Providers that sign in from setup. OpenClaw ("eve") has its own setup. Grok signs in with
    /// its own official `grok login` since grok-parity-1 (Dec 5).
    static let providers = ["claude", "codex", "grok"]

    enum Attempt: Equatable {
        case running(String)
        /// Waiting on the person's Continue/Cancel at Grok's warning (`SetupAccountStatus.replaceWarning`).
        case choosing(String)
        case confirmed
        case cancelled
        case failed(String)
        case unavailable(String)
    }
    /// The latest sign-in attempt per provider: what happened, its place in this
    /// model's event order (`seq`) and the wall time (`at`, informational only).
    /// In memory only.
    @Published private(set) var attempts: [String: (attempt: Attempt, seq: Int, at: Date)] = [:]
    /// What the sign-in tool said when it was cancelled, per provider (Grok: kept, or signed out).
    @Published private(set) var cancelNotes: [String: String] = [:]
    private let connector: SetupSignInConnector
    private let installed: (String) -> Bool
    /// Starts Connections' account check. Returns false if it didn't start (one is
    /// already running, or checks are off here).
    private let refresh: () -> Bool
    private let now: () -> Date
    private var ticket = UUID()
    /// Event order, not wall-clock time: equal or skewed timestamps can't reorder it.
    private var sequence = 0
    private func next() -> Int { sequence += 1; return sequence }
    /// The check this model started and is waiting on (its place in event order).
    private(set) var checkInFlight: Int?
    /// The latest check this model started that has since finished. Only readings
    /// from a check this model started after a sign-in ended, and that has finished,
    /// may replace what that sign-in showed. A check someone else started (the one
    /// setup runs on open, the idle usage refresh) can't undo it, whatever its time.
    private(set) var checkLanded: Int?
    /// A sign-in was confirmed while another check was running; check once that ends.
    private(set) var checkPending = false
    /// Some account check has finished since setup opened. After that, a provider
    /// with no reading is "couldn't check" (a timeout or missing result), never
    /// "not checked yet" and never "signed out".
    private(set) var checkEnded = false

    /// providers-1: who the store's latest check asked (the store's `connectionsAsked`). A
    /// provider it didn't ask has no reading because none was taken: "not checked", never "couldn't
    /// check". Nil (older callers): every provider counts as asked, as before.
    private let asked: (() -> Set<String>)?

    init(connector: SetupSignInConnector, installed: @escaping (String) -> Bool = SetupAccounts.officialToolInstalled, refresh: @escaping () -> Bool,
         asked: (() -> Set<String>)? = nil, now: @escaping () -> Date = Date.init) {
        self.connector = connector; self.installed = installed; self.refresh = refresh; self.asked = asked; self.now = now
    }

    /// The shared resolver `NativeProviderSetup`, the transports and Connections use.
    nonisolated static func officialToolInstalled(_ provider: String) -> Bool {
        ProviderPaths.discover(provider == "codex" ? .codex : provider == "grok" ? .grok : .claude).executable != nil
    }

    var running: String? {
        attempts.first {
            switch $0.value.attempt { case .running, .choosing: return true; default: return false }
        }?.key
    }

    /// What setup shows for a provider. A sign-in that ended (confirmed, cancelled,
    /// failed) shows until a check this model started after it has finished and left
    /// a reading. Readings are shown through the connector's own status, so a failed
    /// or unknown check is never shown as signed out.
    func status(_ provider: String, details: [ConnectionDetail], loading: Bool) -> SetupAccountStatus {
        let detail = details.first { $0.agent == provider }
        if let (attempt, seq, _) = attempts[provider] {
            if case .running(let text) = attempt { return .signingIn(text) }
            if case .choosing(let text) = attempt { return .replaceWarning(text) }
            let replaced = detail != nil && (checkLanded ?? 0) > seq
            if !replaced {
                switch attempt {
                case .confirmed: return .signedIn
                case .cancelled: return .cancelled
                case .failed(let text): return .failed(text)
                case .unavailable(let text): return .signInUnavailable(text)
                case .running, .choosing: break
                }
            }
        }
        if let detail {
            // A reading taken before an install can say "missing"; the tool's file on
            // disk, found by the same discovery, is newer evidence.
            if detail.connectorStatus == .missing, installed(provider) { return loading ? .checking : .notChecked }
            return SetupAccountStatus(detail.connectorStatus)
        }
        if !installed(provider) { return .notInstalled }
        // grok-parity-1: Connections reads Grok only once it's a teammate, so before that no
        // check is coming. Sign in to Grok confirms an existing sign-in without a browser.
        if provider == "grok" { return .notChecked }
        if let asked, !asked().contains(provider) { return .notChecked }
        return loading ? .checking : checkEnded ? .checkUnavailable : .notChecked
    }

    /// Opens the official sign-in. Never counts as connected by itself.
    func signIn(_ provider: String, details: [ConnectionDetail], loading: Bool) {
        guard Self.providers.contains(provider), running == nil, status(provider, details: details, loading: loading).canSignIn else { return }
        let token = UUID(); ticket = token
        cancelNotes[provider] = nil
        attempts[provider] = (.running("Starting the official sign-in…"), next(), now())
        let result = connector.start(provider, progress: { [weak self] text in
            guard let self, self.ticket == token else { return }
            self.attempts[provider] = (self.connector.awaitingChoice ? .choosing(text) : .running(text), self.next(), self.now())
        }, ended: { [weak self] end in
            guard let self, self.ticket == token else { return }
            switch end {
            case .confirmed:
                self.attempts[provider] = (.confirmed, self.next(), self.now())
                self.startCheck(retryLater: true)
            case .notConfirmed(let text):
                self.attempts[provider] = (.failed(text.isEmpty ? Self.notConfirmed(provider) : text), self.next(), self.now())
            }
        })
        guard ticket == token else { return }
        if !result.started {
            ticket = UUID()
            attempts[provider] = (.unavailable(result.reason.isEmpty ? "Sign-in isn't available here. You can sign in later from Teammates." : result.reason), next(), now())
        }
    }

    /// Stops waiting for a pending sign-in. Later word from that attempt is ignored.
    /// The provider may already have finished signing in; nothing is signed out.
    func cancel() {
        guard let provider = running else { return }
        ticket = UUID()
        connector.cancel()
        let note = connector.cancelNote
        cancelNotes[provider] = note.isEmpty ? nil : note
        attempts[provider] = (.cancelled, next(), now())
    }
    /// Continue at Grok's warning: the person chose to sign in again.
    func continueSignIn() {
        guard let provider = running, case .choosing = attempts[provider]?.attempt else { return }
        connector.continueSignIn()
    }

    /// Re-reads existing sign-ins. Ended attempts stay until the new reading lands.
    func checkAgain(loading: Bool) {
        guard running == nil, !loading else { return }
        startCheck(retryLater: false)
    }
    /// Checks as soon as it can: now, or when the running check or sign-in ends.
    /// Used after Install for me.
    func checkSoon(loading: Bool) {
        if loading || running != nil { checkPending = true } else { startCheck(retryLater: true) }
    }
    /// The store's check finished (`connectionsLoading` went false). If it was this
    /// model's check, its readings may now replace older sign-in results. Then runs
    /// the follow-up a confirmation couldn't start.
    func checkFinished() {
        objectWillChange.send()
        checkEnded = true
        if let started = checkInFlight { checkLanded = started; checkInFlight = nil }
        guard checkPending, running == nil else { return }
        checkPending = false
        startCheck(retryLater: false)
    }
    private func startCheck(retryLater: Bool) {
        let order = next()
        if refresh() { checkInFlight = order; checkPending = false } else if retryLater { checkPending = true }
    }

    static func notConfirmed(_ provider: String) -> String {
        provider == "codex" ? "ChatGPT sign-in was not confirmed." : provider == "grok" ? "Grok sign-in was not confirmed." : "Claude sign-in was not confirmed."
    }
}

/// Plain-words copy for the Accounts step, kept here so tests can check it.
enum SetupAccountCopy {
    /// Signing in proves the account, not the plan. NativeProviderSetup checks the
    /// account type (ChatGPT, or a claude.ai login), not entitlement.
    static func requirement(_ provider: String) -> String {
        if provider == "grok" {
            return "Sign in with your Grok account (grok.com or X). Signing in confirms the account only. Whether your plan includes Grok Build is up to SpaceXSI, and that shows when Grok connects or starts working. No API keys."
        }
        return provider == "codex"
            ? "Sign in with your ChatGPT account. Signing in confirms the account only. Whether your plan includes Codex is up to OpenAI, and that shows when Codex connects or starts working. No API keys."
            : "Sign in with your Claude account. Signing in confirms the account only. Whether your plan includes Claude Code is up to Anthropic, and that shows when Claude connects or starts working. No API keys."
    }
    static let openClaw = "OpenClaw is set up separately. It runs through your own OpenClaw Gateway and its own account setup, so there's no sign-in here. Once OpenClaw is running, connect it from Teammates."
    /// The card's own two lines; the full note is under Details.
    static let openClawShort = "OpenClaw runs through your own OpenClaw Gateway, so there's no sign-in here. Connect it from Teammates once it's running."
    /// The two plain lines on an account card. The plan note, paths, terms and the full
    /// state (`line`) are under the card's Details.
    static func card(_ status: SetupAccountStatus, install: ConnectorInstallState, provider: String, note: String? = nil) -> String {
        let codex = provider == "codex", grok = provider == "grok"
        let tool = codex ? "Codex" : grok ? "Grok" : "Claude Code", account = codex ? "ChatGPT" : grok ? "Grok" : "Claude", company = codex ? "OpenAI" : grok ? "SpaceXSI" : "Anthropic"
        if install == .stopping { return "Stopping the installer. You can try again once it has stopped." }
        if install.isActive { return "Installing \(tool) with \(company)'s official installer. This usually takes a minute or two." }
        if status != .signedIn {
            if install == .cancelled { return "Install cancelled. Install \(tool) again when you're ready." }
            if install.isFailure { return "\(tool) didn't finish installing. Try again, or see Details for the official guide." }
        }
        switch status {
        case .signedIn: return codex ? "Codex is ready to work with you." : grok ? "Grok is ready to work with you." : "Claude is ready to work with you."
        case .notInstalled: return codex ? "Codex works through OpenAI's official Codex tool. Install it, then sign in with your ChatGPT account."
            : grok ? "Grok works through Grok Build, SpaceXSI's official tool. Install it, then sign in with your Grok account."
            : "Claude works through Claude Code, Anthropic's official tool. Install it, then sign in with your Claude account."
        case .checking: return "Checking whether \(tool) is already signed in."
        case .notChecked, .signedOut: return "\(tool) is installed. Sign in with your \(account) account to finish."
        case .signingIn(let text): return text.isEmpty ? "Finish signing in in your browser." : text
        case .replaceWarning(let text): return text
        case .checkUnavailable: return "Silkwire couldn't check your account just now. Sign in, or check again."
        case .unsupportedAccount: return "\(tool) is signed in with an API key. Sign in with your \(account) account instead."
        // Grok's own words: a cancel can leave the person signed out of Grok (its login had started)
        // or change nothing, and its failures say which; a generic line would hide that.
        case .cancelled: return note ?? (grok ? "Sign-in cancelled. Check again to see whether Grok is still signed in." : "Sign-in didn't finish. You can try again now, or later from Teammates.")
        case .failed(let text): return grok ? text : "Sign-in wasn't confirmed. Try again, or see Details for what happened."
        case .signInUnavailable(let text): return text
        }
    }
    static func line(_ status: SetupAccountStatus, provider: String, note: String? = nil) -> String {
        let tool = provider == "codex" ? "Codex" : provider == "grok" ? "Grok Build" : "Claude Code"
        let account = provider == "codex" ? "ChatGPT" : provider == "grok" ? "Grok" : "Claude"
        switch status {
        case .notChecked: return "\(tool) is installed on this Mac. Your account hasn't been checked yet."
        case .checking: return "Checking for an existing sign-in…"
        case .notInstalled: return "\(tool) isn't on this Mac yet. Choose Install \(tool) to add the official version, or install it yourself with the official installation guide."
        case .signedOut: return "\(tool) is installed, and it reports that no one is signed in to it."
        case .signingIn(let text): return text
        case .replaceWarning(let text): return text
        case .signedIn: return "Account signed in. This doesn't show whether your plan includes \(tool)."
        case .checkUnavailable: return "Silkwire couldn't check your account just now. That doesn't mean you're signed out. Check again, or sign in."
        case .unsupportedAccount: return "This is signed in with an API key. Silkwire only uses \(account) account sign-in, never API keys."
        case .cancelled:
            if let note { return note }
            // Grok's login empties its saved sign-in as soon as it starts, so "Silkwire doesn't sign
            // you out" isn't Grok's to promise.
            return provider == "grok" ? "Sign-in cancelled. Check again to see whether Grok is still signed in."
                : "Silkwire stopped waiting for sign-in. If you already finished in the browser, you may still be signed in. Silkwire doesn't sign you out. Check again to see."
        case .failed(let text): return text
        case .signInUnavailable(let text): return text
        }
    }
    /// The card's one action keeps its words in every state: a retry is the same sign-in.
    static func button(_ status: SetupAccountStatus, provider: String) -> String {
        provider == "codex" ? "Sign in to Codex" : provider == "grok" ? "Sign in to Grok" : "Sign in to Claude"
    }
}
