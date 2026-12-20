import SwiftUI
import Combine

struct GrokTeammatePreferences: Codable, Equatable {
    var created = false
    var name = "Grok"
    var authorAliases: [String] = []
}
/// Library-scoped display snapshot, following LocalOpenClawSeat's existing pattern.
/// Stable provider/session keys never depend on a display name.
enum GrokSeat {
    private static let lock = NSLock()
    private static var preferences = GrokTeammatePreferences()
    static var current: GrokTeammatePreferences { lock.lock(); defer { lock.unlock() }; return preferences }
    static var authorAliases: Set<String> { Set(current.authorAliases + [current.name, "Grok"]) }
    static func activate(_ value: GrokTeammatePreferences) { lock.lock(); preferences = value; lock.unlock() }
}

enum GrokSetupState: Equatable {
    case notChecked, checking, missing, unsupportedHelper, validationRequired, signInRequired, connected, failed, cancelled
    var label: String {
        switch self {
        case .notChecked: return "Not connected · account not checked"
        case .checking: return "Checking Grok Build…"
        case .missing: return "Grok Build not found"
        case .unsupportedHelper: return "Helper changed or version unsupported"
        case .validationRequired: return "Helper validation required"
        case .signInRequired: return "Official sign-in required"
        case .connected: return "Authentication confirmed · no conversation started"
        case .failed: return "Connection not confirmed"
        case .cancelled: return "Connection cancelled"
        }
    }
}

@MainActor final class GrokConnectionSetup: ObservableObject {
    @Published private(set) var state: GrokSetupState = .notChecked
    @Published private(set) var message = "Connect checks the helper and authentication only. It creates no Project, teammate, room or provider session, and sends no inference prompt."
    private let configuration: GrokHelperConfiguration
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private var transport: NativeGrokTransport?
    init(configuration: GrokHelperConfiguration = .official) { self.configuration = configuration }
    /// grok-parity-1: what NativeProviderSetup runs for Sign in with Grok (no Terminal needed).
    static let signInCommand = "grok --no-auto-update login --oauth"
    static let signInPreparation = "Choose Sign in with Grok: if Grok is already signed in on this Mac, Silkwire uses that sign-in. If not, Silkwire runs Grok's official sign-in, which opens your browser. Signing in again signs you out of Grok in every app on this Mac, including Grok in Silkwire, so Silkwire asks first. No room changes."
    func connect() {
        guard state != .checking else { return }
        generation = UUID(); let token = generation
        state = .checking
        task = Task { [weak self] in
            guard let self else { return }
            let probe = NativeGrokTransport(configuration: self.configuration); self.transport = probe
            do {
                // Logical probe identity is discarded, never stored in a room.
                _ = try await probe.connect(nil, capabilities: "")
                guard self.generation == token, !Task.isCancelled else { return }
                self.state = .connected; self.message = "The helper confirmed cached-token authentication. Subscription entitlement, model availability and replies remain unverified. Add a named teammate and choose Project membership separately."
            } catch {
                guard self.generation == token, !Task.isCancelled else { return }
                if !self.configuration.installed { self.state = .missing; self.message = "Grok isn't installed on this Mac yet. Choose Install for me, or use the setup guide." }
                else if error is GrokHelperFailure {
                    self.state = self.configuration.isSynthetic ? .unsupportedHelper : .validationRequired
                    self.message = error.localizedDescription
                } else if (error as NSError).userInfo["grokFailure"] as? String == "signInRequired" {
                    self.state = .signInRequired; self.message = "Grok authentication was not confirmed. No session or prompt was created. " + Self.signInPreparation
                } else { self.state = .failed; self.message = "Grok helper connection was not confirmed. No conversation was started." }
            }
            probe.close(); self.transport = nil; self.task = nil
        }
    }
    func cancel() {
        generation = UUID(); task?.cancel(); task = nil; transport?.close(); transport = nil
        if state == .checking { state = .cancelled; message = "Grok connection cancelled. No membership or sign-in was changed." }
    }
}


struct GrokConnectionCard: View {
    @ObservedObject var store: ConversationStore
    /// grok-parity-1: Teammates' own sign-in and installer, the same ones setup uses. Without them
    /// (a caller that has none) the card shows the sign-in text instead of the buttons.
    var signIn: NativeProviderSetup? = nil
    var installer: ConnectorInstaller? = nil
    @StateObject private var setup = GrokConnectionSetup()
    @State private var teammateName = "Grok"
    @State private var projectID: UUID?
    @State private var problem = ""
    @State private var showSignIn = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Grok · SpaceXSI").font(.headline); Spacer(); Text(setup.state.label).font(.caption).foregroundStyle(.secondary) }
            Text(setup.message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            if let signIn, let installer {
                GrokSignInRow(store: store, setup: signIn, installer: installer) { setup.connect() }
            }
            HStack {
                Button("Connect Grok") { setup.connect() }.disabled(setup.state == .checking || signIn?.agent != nil || store.environment.agentTest || store.environment.remoteTest)
                if setup.state == .checking { ProgressView().controlSize(.small); Button("Cancel") { setup.cancel() } }
                if signIn == nil { Button("How to sign in…") { showSignIn.toggle() } }
                Link("Setup guide ↗", destination: URL(string: "https://docs.x.ai/build/overview")!)
            }
            if showSignIn { Text(GrokConnectionSetup.signInPreparation).font(.caption).foregroundStyle(.secondary) }
            Divider()
            TextField("Teammate name", text: $teammateName).textFieldStyle(.roundedBorder)
            if store.preferences.grok.created {
                Button("Save Grok name") { problem = store.renameGrokTeammate(teammateName) ? "" : store.nameRefusal(teammateName, for: "grok") }
            } else {
                Button("Create Grok teammate") { problem = store.createGrokTeammate(name: teammateName) ? "" : store.nameRefusal(teammateName, for: "grok") }
            }
            Text("Creating or renaming keeps the stable Grok identity and existing history. It does not add Grok to a Project.").font(.caption).foregroundStyle(.secondary)
            if store.preferences.grok.created {
                Picker("Project", selection: $projectID) {
                    Text("Choose a Project").tag(UUID?.none)
                    ForEach(store.projects) { project in Text(project.name).tag(Optional(project.id)) }
                }
                Button("Add Grok to selected Project") {
                    if let projectID { problem = store.addGrokToProject(projectID) ? "" : "Grok is already in this Project, or a room is busy." }
                }.disabled(projectID == nil || !store.everyRoomIdle)
                Text("Then connect that room when ready. No provider session or prompt is created here.").font(.caption).foregroundStyle(.secondary)
            }
            if !problem.isEmpty { Text(problem).font(.caption).foregroundStyle(.orange) }
            Text("Model and effort are set in Team Settings and sent on the next message. Fast is a reported model variant, such as Grok 4.7 Fast. Image input still requires the helper's advertised ACP capability. Built-in tools stay off.").font(.caption).foregroundStyle(.secondary)
        }.padding(16).background(SilkwireTheme.wash(0.025), in: RoundedRectangle(cornerRadius: 10))
            .onAppear { teammateName = store.preferences.grok.name }
            .onDisappear { setup.cancel() }
    }
}


/// grok-parity-1 item 8: Install for me (Grok's official installer, after consent, shown inline so
/// no second sheet opens over Add teammate) and Sign in with Grok, from Settings › Teammates.
/// Only Grok's own install and sign-in change: no room is reset and no other teammate (Claude,
/// Codex) signs out. Grok's own sign-in is another matter: see GrokReplaceChoice.
struct GrokSignInRow: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject var setup: NativeProviderSetup
    @ObservedObject var installer: ConnectorInstaller
    /// Checks the connection again once Grok confirms the sign-in.
    var confirmed: () -> Void = {}
    @State private var installedNow = false
    private var installed: Bool { installedNow || ProviderPaths.discover(.grok).executable != nil }
    private var plan: ConnectorInstallPlan { ConnectorInstallPlan.official("grok")! }
    private var locked: Bool { store.environment.agentTest || store.environment.remoteTest || store.storageError != nil }
    private var showsInstall: Bool {
        let install = installer.state("grok")
        return !installed || install.isActive || install.isFailure || install == .cancelled
    }
    /// The sign-in buttons this row shows now, and whether each can be pressed.
    private var signInControls: [(control: GrokSignInControl, enabled: Bool)] {
        guard !showsInstall else { return [] }
        return GrokSignInControls.shown(setup).map { ($0, $0 != .signIn || !(setup.agent != nil || installer.active != nil || locked)) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if installer.consent?.provider == "grok" {
                InstallConsentView(plan: plan, install: { installer.confirm() }, cancel: { installer.decline() })
                    .background(SilkwireTheme.wash(0.04), in: RoundedRectangle(cornerRadius: 10))
            }
            HStack(spacing: 10) {
                let install = installer.state("grok")
                if showsInstall {
                    if install.isActive {
                        ProgressView().controlSize(.small)
                        Button("Cancel install") { installer.cancel() }
                    } else {
                        Button(install.isFailure || install == .cancelled ? "Try installing again…" : "Install for me…") { installer.request("grok") }
                            .disabled(installer.active != nil || setup.agent != nil || locked)
                    }
                } else {
                    if setup.agent == "grok" && !setup.grokChoice { ProgressView().controlSize(.small) }
                    ForEach(signInControls, id: \.control) { item in
                        Button(item.control.rawValue) { GrokSignInControls.perform(item.control, setup: setup, store: store, confirmed: confirmed) }
                            .disabled(!item.enabled)
                            .keyboardShortcut(item.control == .continueSignIn ? .defaultAction : nil)
                    }
                }
            }
            if let line = ConnectorInstallCopy.line(installer.state("grok"), plan: plan) { Text(line).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            if setup.agent == "grok" || (!setup.message.isEmpty && setup.agent == nil) {
                Text(setup.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("Silkwire never asks for your password or API key.").font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: installer.state("grok")) { _, value in if case .installed = value { installedNow = true } }
        .grokSignInTestSurface("Add teammate › Grok") { [self] in
            GrokSignInControls.actions(signInControls.filter(\.enabled).map(\.control), setup: setup, store: store, confirmed: confirmed)
        }
    }
}

/// grok-parity-1 fix (Codex review, Dec 5): the Grok sign-in buttons a Teammates surface shows,
/// from the shared sign-in's state. Add teammate › Grok (GrokSignInRow) and Grok's Teammates page
/// draw exactly these and run `perform`; tests press the same ones through `testSurfaces`.
/// - Grok found a saved sign-in it won't accept: Cancel (keeps it) and Continue (sign in again,
///   which empties it at once, grok 1.0.104, signing Grok out in every app on this Mac). The
///   warning is NativeProviderSetup.message meanwhile; nothing has changed until Continue.
/// - Grok's login is running: Cancel sign-in (then the person is signed out of Grok, and told so).
enum GrokSignInControl: String, CaseIterable, Hashable {
    case signIn = "Sign in with Grok…", cancelSignIn = "Cancel sign-in", cancel = "Cancel", continueSignIn = "Continue"
}
@MainActor enum GrokSignInControls {
    static func shown(_ setup: NativeProviderSetup, idle: [GrokSignInControl] = [.signIn]) -> [GrokSignInControl] {
        guard setup.agent == "grok" else { return setup.agent == nil ? idle : [] }
        return setup.grokChoice ? [.cancel, .continueSignIn] : [.cancelSignIn]
    }
    static func perform(_ control: GrokSignInControl, setup: NativeProviderSetup, store: ConversationStore, confirmed: @escaping () -> Void = {}) {
        switch control {
        case .signIn: setup.signIn("grok") { store.refreshConnections(); confirmed() }
        case .cancelSignIn, .cancel: setup.cancel()
        case .continueSignIn: setup.continueGrokSignIn()
        }
    }
    static func actions(_ controls: [GrokSignInControl], setup: NativeProviderSetup, store: ConversationStore, confirmed: @escaping () -> Void = {}) -> [GrokSignInControl: () -> Void] {
        Dictionary(uniqueKeysWithValues: controls.map { control in (control, { perform(control, setup: setup, store: store, confirmed: confirmed) }) })
    }
    #if SILKWIRE_TEST_HARNESS
    /// Tests only: each Grok sign-in surface on screen, by name: the buttons it shows and can press now.
    static var testSurfaces: [String: () -> [GrokSignInControl: () -> Void]] = [:]
    #endif
}
extension View {
    /// Tests only: registers a surface's live Grok sign-in buttons (see GrokSignInControls).
    func grokSignInTestSurface(_ name: String, _ controls: @escaping @MainActor () -> [GrokSignInControl: () -> Void]) -> some View {
        #if SILKWIRE_TEST_HARNESS
        return onAppear { GrokSignInControls.testSurfaces[name] = controls }
        #else
        return self
        #endif
    }
}
/// Cancel and Continue at Grok's warning (see GrokSignInControl), as Grok's Teammates page shows them.
struct GrokReplaceChoice: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject var setup: NativeProviderSetup
    var body: some View {
        HStack(spacing: 10) {
            ForEach(GrokSignInControls.shown(setup), id: \.self) { control in
                Button(control.rawValue) { GrokSignInControls.perform(control, setup: setup, store: store) }
                    .settingsButton(control == .continueSignIn ? .primary : .normal, small: true)
                    .keyboardShortcut(control == .continueSignIn ? .defaultAction : nil)
            }
        }
    }
}
