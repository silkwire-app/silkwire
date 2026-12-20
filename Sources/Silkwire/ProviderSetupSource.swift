import Foundation
import Combine

/// providers-1 (CC2): the real `ProviderSetupSource` for CC1's setup window and Add a teammate
/// picker. It draws on what Silkwire already has: file-only detection (`ProviderScan`), the
/// official install (`ConnectorInstaller`, after consent), the official sign-in (`SetupAccounts`
/// over `NativeProviderSetup`, Grok's saved-login check and warning included) and the library's
/// list (`ConversationStore.addTeammates` / `providerState`).
///
/// What it never does by itself:
/// - `detect()` stats files and reads two small Info.plists: no tool runs, nothing is written.
/// - `state(_:)` reads saved state and the latest readings: it starts nothing.
/// - `connect(_:)` for a missing tool only raises the install consent. After the install it
///   detects again and stops: signing in is the person's next press, never automatic.
///   For a tool that's here, Claude and Codex are read first (a read-only account check): already
///   signed in → added, no browser; otherwise the official sign-in. Grok's own sign-in does that
///   check itself (its saved login, never replaced unasked).
/// - Only a confirmed sign-in adds the teammate to the list (then `.ready`). A cancelled or failed
///   one adds nothing. Picking a provider in the UI calls nothing here.
@MainActor final class StoreProviderSetupSource: ObservableObject, ProviderSetupSource {
    let store: ConversationStore
    let accounts: SetupAccounts
    let installer: ConnectorInstaller
    let changed: AnyPublisher<Void, Never>
    /// The latest detection. Nil until `detect()`: every provider is `.checking`.
    private(set) var scan: ProviderScan?
    private let scanner: () -> ProviderScan
    private let tick = PassthroughSubject<Void, Never>()
    private var watching: Set<AnyCancellable> = []
    /// Providers this source started a sign-in for: its account checks name them (not added yet).
    private var signingIn: Set<String> = []
    /// Sign-in confirmations already turned into list membership (by SetupAccounts' event order).
    private var handled: [String: Int] = [:]
    /// Claude/Codex: `connect` reads the account first (their sign-in opens a browser even when
    /// already signed in). Each waits here for a check that asked it.
    private var checkingFirst: Set<String> = []
    /// Ones whose check-first has started its own check (so a check already running when connect was
    /// pressed, which may not have asked it, is followed by one that does).
    private var checkStarted: Set<String> = []

    /// - `connector`: the sign-in tool (default: the official tools through `NativeSetupSignIn`).
    /// - `installer`: Install for me (default: the companies' own installers, after consent).
    /// - `scanner`: detection (default: this Mac's launchers and /Applications).
    init(store: ConversationStore, connector: SetupSignInConnector? = nil, installer: ConnectorInstaller? = nil,
         scanner: (() -> ProviderScan)? = nil) {
        self.store = store
        let installer = installer ?? ConnectorInstaller()
        self.installer = installer
        self.scanner = scanner ?? { ProviderScan.scan() }
        var installedNow: (String) -> Bool = { _ in false }
        var namedNow: () -> [String] = { [] }
        accounts = SetupAccounts(connector: connector ?? NativeSetupSignIn(), installed: { installedNow($0) }, refresh: { [weak store] in
            guard let store, !store.connectionsLoading else { return false }
            store.refreshConnections(including: namedNow()); return store.connectionsLoading
        }, asked: { [weak store] in store?.connectionsAsked ?? [] })
        changed = Publishers.MergeMany(store.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                                       accounts.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                                       installer.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                                       tick.eraseToAnyPublisher()).eraseToAnyPublisher()
        installedNow = { [weak self] agent in self?.toolPresent(agent) ?? false }
        namedNow = { [weak self] in self.map { Array($0.signingIn).sorted() } ?? [] }
        let accounts = self.accounts
        store.$connectionsLoading.removeDuplicates().dropFirst().sink { [weak self] loading in
            if !loading { Task { @MainActor in accounts.checkFinished(); self?.checkFirstLanded() } }
        }.store(in: &watching)
        accounts.$attempts.sink { [weak self] attempts in
            Task { @MainActor in self?.addConfirmed(attempts) }
        }.store(in: &watching)
        // After Install for me: look again. Nothing else starts (signing in is the next press).
        installer.onInstalled = { [weak self] _ in self?.detect() }
    }

    func detect() { scan = scanner(); tick.send() }

    /// Whether the official tool the agent talks through is on this Mac (latest detection).
    func toolPresent(_ agent: String) -> Bool {
        guard let scan else { return false }
        switch agent {
        case "claude": return scan.claudeCode != nil
        case "codex": return scan.codex != nil
        case "grok": return scan.grok != nil
        default: return false
        }
    }

    func state(_ provider: SetupProvider) -> ProviderSetupState {
        guard let scan else { return .checking }
        let base = store.providerState(provider, scan: scan)
        guard let agent = provider.agent else { return base }
        let install = installer.state(agent)
        if install.isActive {
            return .connecting(SetupAccountCopy.card(.notInstalled, install: install, provider: agent))
        }
        if (install.isFailure || install == .cancelled), !toolPresent(agent) {
            return .problem(SetupAccountCopy.card(.notInstalled, install: install, provider: agent))
        }
        if checkingFirst.contains(agent) { return .connecting("Checking whether \(provider.familiarName) is already signed in…") }
        guard accounts.attempts[agent] != nil else { return base }
        let status = accounts.status(agent, details: store.connectionDetails, loading: store.connectionsLoading)
        switch status {
        case .signingIn(let text): return .connecting(text.isEmpty ? "Finish signing in in your browser." : text)
        case .replaceWarning(let text): return .waitingOnYou(text)
        case .cancelled, .failed, .signInUnavailable:
            return .problem(SetupAccountCopy.card(status, install: install, provider: agent, note: accounts.cancelNotes[agent]))
        case .signedIn:
            // Confirmed and added: ready even before the next account check lands.
            if case .reconnectNeeded = base { return base }
            if case .ready = base { return base }
            return base.isOnList ? .ready(base.seats) : base
        default: return base
        }
    }

    func connect(_ provider: SetupProvider) {
        guard let agent = provider.agent, scan != nil, !store.environment.agentTest, !store.environment.remoteTest,
              checkingFirst.isEmpty, accounts.running == nil, installer.active == nil else { return }   // OpenRouter: the UI's key sheet
        // Look again before offering to install: it may have been installed since the last look.
        if !toolPresent(agent) { scan = scanner() }
        if !toolPresent(agent) {
            installer.request(agent)
        } else if agent != "grok", !checkingFirst.contains(agent), accounts.running == nil {
            // Grok's sign-in checks its saved login itself (and never replaces it unasked).
            signingIn = [agent]
            checkingFirst.insert(agent); checkStarted.remove(agent)
            startCheckFirst()
        } else if agent == "grok" {
            signIn(agent)
        }
        tick.send()
    }

    private func signIn(_ agent: String) {
        signingIn = [agent]
        accounts.signIn(agent, details: store.connectionDetails, loading: store.connectionsLoading)
    }
    private func startCheckFirst() {
        guard !store.connectionsLoading else { return }   // checkFirstLanded starts it when the running one ends
        store.refreshConnections(including: Array(signingIn).sorted())
        if store.connectionsLoading { checkStarted.formUnion(checkingFirst) }
        else { for agent in checkingFirst { checkingFirst.remove(agent); signIn(agent) } }   // no check possible here: sign in
    }
    /// A check ended: each provider it asked is either already signed in (added, no browser) or
    /// goes on to the official sign-in. One it didn't ask gets its own check.
    private func checkFirstLanded() {
        guard !checkingFirst.isEmpty else { return }
        for agent in checkingFirst where checkStarted.contains(agent) && store.connectionsAsked.contains(agent) {
            checkingFirst.remove(agent); checkStarted.remove(agent)
            signingIn.remove(agent)
            if store.connectionDetails.first(where: { $0.agent == agent })?.connectorStatus == .confirmed {
                if !store.isTeammateAdded(agent), !store.addTeammates([agent]) {
                    store.status = "Silkwire couldn't add \(names[agent] ?? agent) to your teammates. Try again."
                }
            } else {
                signIn(agent)
            }
        }
        if !checkingFirst.isEmpty { startCheckFirst() }
        tick.send()
    }

    func cancelPending() {
        checkingFirst.removeAll()
        checkStarted.removeAll()
        signingIn.removeAll()
        accounts.cancel()
        installer.cancel()
    }

    func cancel(_ provider: SetupProvider) {
        guard let agent = provider.agent else { return }
        signingIn.remove(agent)
        if checkingFirst.remove(agent) != nil { checkStarted.remove(agent) }
        else if installer.consent?.provider == agent { installer.decline() }
        else if installer.active == agent { installer.cancel() }
        else { accounts.cancel() }
        tick.send()
    }

    func continueChoice(_ provider: SetupProvider) { accounts.continueSignIn() }

    var listMembers: [String] { store.addedTeammates + (store.preferences.openRouterSeats ?? []).map(\.agent) }

    var installConsent: ConnectorInstallPlan? { installer.consent }
    func confirmInstall() { installer.confirm() }
    func declineInstall() { installer.decline() }

    /// A sign-in SetupAccounts saw confirmed puts that teammate on the list (once per confirmation).
    private func addConfirmed(_ attempts: [String: (attempt: SetupAccounts.Attempt, seq: Int, at: Date)]) {
        for (agent, entry) in attempts where entry.attempt == .confirmed && handled[agent] != entry.seq {
            signingIn.remove(agent)
            handled[agent] = entry.seq
            if !store.isTeammateAdded(agent), !store.addTeammates([agent]) {
                store.status = "Signed in, but Silkwire couldn't add \(names[agent] ?? agent) to your teammates. Try again."
            }
            tick.send()
        }
    }
}
