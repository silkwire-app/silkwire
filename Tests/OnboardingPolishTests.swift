import Foundation
import AppKit

/// Onboarding polish, pass 1 (Jason's clean-VM walkthrough, Nov 26): the rules behind the
/// screens, checked without drawing. The drawn screens and the required path are in
/// OnboardingPolishShotsTests (run with --offscreen). Synthetic libraries and fake tools only:
/// no provider, account, browser, installer download or real library is touched.

@MainActor private final class SilentTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { saved ?? ProviderIdentity(id: "synthetic-" + UUID().uuidString) }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic: no providers") }
}

@MainActor private final class PolishConnector: SetupSignInConnector {
    var ended: ((SetupSignInEnd) -> Void)?
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) { self.ended = ended; return (true, "") }
    func cancel() {}
}

@main struct OnboardingPolishTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("OnboardingPolish-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        func detail(_ agent: String, installed: Bool = true, status: ConnectorStatus) -> ConnectionDetail {
            ConnectionDetail(agent: agent, installed: installed, signedIn: status == .confirmed, account: "fixture", model: "fixture", effort: "fixture", speed: "fixture", permissions: "fixture", usage: [], models: [], note: nil, checkedAt: Date(), accountStatus: status)
        }
        let onboarding = try String(contentsOfFile: "Sources/Silkwire/Onboarding.swift", encoding: .utf8)
        let kit = try String(contentsOfFile: "Sources/Silkwire/OnboardingKit.swift", encoding: .utf8)

        // MARK: 1. Welcome
        check(onboarding.contains("\"A few minutes to set up\"") && !onboarding.contains("About two minutes"), "welcome: 'A few minutes to set up'")

        // MARK: 5a. The starting message greets its recipient
        check(SetupCopy.greeting(name: "John", recipients: ["Claude"]) == "Hi Claude, I'm John!", "greeting: one-on-one with Claude says 'Hi Claude, I'm John!'")
        check(SetupCopy.greeting(name: "John", recipients: ["Codex"]) == "Hi Codex, I'm John!", "greeting: one-on-one with Codex names Codex")
        check(SetupCopy.greeting(name: "John", recipients: ["Claude", "Codex"]) == "Hi team, I'm John!", "greeting: 'Hi team' only when the message goes to several")
        check(SetupCopy.greeting(name: "", recipients: ["Claude"]) == "Hi Claude!", "greeting: no name yet still greets the recipient")
        for unusable in [nil, "", "  ", "Your teammate"] as [String?] {
            check(SetupCopy.greeting(name: "John", recipients: [unusable]) == "Hi, I'm John!", "greeting: an unusable recipient name (\(unusable.map { "\"\($0)\"" } ?? "nil")) falls back to a plain Hi")
        }
        var neverEmpty = true
        for name in ["", "John", "Ana María"] {
            for recipients in [[], ["Claude"], ["Codex"], [nil], [""], ["Claude", "Codex"], ["Claude", nil, "Codex"]] as [[String?]] {
                for folder in [nil, "Projects"] as [String?] {
                    let text = SetupCopy.opener(name: name, folder: folder, recipients: recipients)
                    if text.contains("Hi ,") || text.contains("Hi  ") || !text.hasPrefix("Hi") { neverEmpty = false; print("BAD opener: " + text) }
                }
            }
        }
        check(neverEmpty, "greeting: no combination of name, recipients and folder ever produces 'Hi , …' (the walkthrough bug)")
        let solo = SetupCopy.opener(name: "John", folder: nil, recipients: ["Claude"])
        check(solo.hasPrefix("Hi Claude, I'm John! ") && solo.contains("a quick intro") && !solo.contains("intros") && !solo.contains("tell me your name"), "opener: a one-on-one asks one teammate for one intro")
        check(SetupCopy.opener(name: "John", folder: "Projects", recipients: ["Claude", "Codex"]).hasPrefix("Hi team, I'm John! Let's start with quick intros"), "opener: a group asks for intros")
        check(!SetupCopy.tour(folder: nil, several: false).contains("each") && SetupCopy.tour(folder: nil, several: true).contains("each"), "suggestions: 'each of you' only for several")
        check(!SetupCopy.brainstorm(several: false).contains("Each of you") && SetupCopy.brainstorm(several: true).contains("Each of you"), "suggestions: brainstorm matches the room")
        check(!onboarding.contains("openerRecipients") && !onboarding.contains("setDraft("), "wiring (onboarding-picker-1): setup writes no starting message; the room opens with nothing sent")

        // MARK: 3. Continue rule and label
        let none = SetupCopy.accountsContinue(picked: ["claude", "codex"], ready: [])
        check(!none.enabled && none.title == "Continue" && none.reason == "Connect one teammate to continue", "continue: disabled with 'Connect one teammate to continue' until one is signed in")
        let some = SetupCopy.accountsContinue(picked: ["claude", "codex"], ready: ["claude"])
        check(some.enabled && some.title == "Continue" && some.reason == "1 of 2 connected. You can connect the others later.", "Continue reports partial readiness without naming a provider")
        let all = SetupCopy.accountsContinue(picked: ["claude", "codex"], ready: ["claude", "codex"])
        check(all.enabled && all.title == "Continue", "continue: everyone ready is plain 'Continue'")
        check(SetupCopy.accountsContinue(picked: ["eve"], ready: ["eve"]).enabled, "continue: an OpenClaw-only team continues once its Gateway is ready")
        check(!SetupCopy.accountsContinue(picked: ["claude"], ready: ["codex"]).enabled, "continue: a ready teammate who wasn't picked doesn't count")
        check(!onboarding.contains("\"Skip for now\" }") && onboarding.contains("case .connect: return plan.title") && onboarding.contains("case .connect: return !plan.enabled") && !onboarding.contains("case .setUp(let provider)"), "wiring (onboarding-picker-1): Connect's button follows the provider states, and the rule guards the action")
        check(onboarding.contains("Button(\"Exit setup\", action: exitSetup)") && !onboarding.contains("\"Set up later\""), "wiring (onboarding-picker-1): Exit setup replaces Set up later")

        // MARK: 2. Team badges
        for provider in ["claude", "codex"] {
            let tool = provider == "codex" ? "Codex" : "Claude"
            check(SetupCopy.teamBadge(provider, status: .notInstalled) == SetupBadge(text: "Set up \(tool) next", ready: false), "badge \(provider): not installed says 'Set up \(tool) next' in grey")
            for status in [SetupAccountStatus.notChecked, .signedOut, .cancelled, .failed("x"), .checkUnavailable, .unsupportedAccount, .signInUnavailable("x")] {
                check(SetupCopy.teamBadge(provider, status: status) == SetupBadge(text: "Sign in next", ready: false), "badge \(provider): installed, not signed in (\(status)) says 'Sign in next' in grey")
            }
            check(SetupCopy.teamBadge(provider, status: .signedIn) == SetupBadge(text: "Ready", ready: true), "badge \(provider): installed and signed in is the only green 'Ready'")
        }
        let badgeTexts = ["claude", "codex"].flatMap { p in [SetupAccountStatus.notInstalled, .notChecked, .checking, .signedOut, .signedIn].map { SetupCopy.teamBadge(p, status: $0).text } }
        check(badgeTexts.allSatisfy { !$0.contains("…") && !$0.contains("...") }, "badges: no ellipsis")
        // Through the real readings pipeline (SetupAccounts over connector readings).
        do {
            let accounts = SetupAccounts(connector: PolishConnector(), installed: { $0 == "codex" }, refresh: { false })
            check(SetupCopy.teamBadge("claude", status: accounts.status("claude", details: [detail("claude", installed: false, status: .signedOut)], loading: false)).text == "Set up Claude next", "badge pipeline: Claude Code missing → 'Set up Claude next'")
            check(SetupCopy.teamBadge("codex", status: accounts.status("codex", details: [detail("codex", status: .signedOut)], loading: false)).text == "Sign in next", "badge pipeline: Codex installed, signed out → 'Sign in next'")
            let ready = SetupCopy.teamBadge("codex", status: accounts.status("codex", details: [detail("codex", status: .confirmed)], loading: false))
            check(ready.ready && ready.text == "Ready", "badge pipeline: Codex installed and signed in → green 'Ready'")
        }
        check(SetupTeammate.all.map(\.id) == ["claude", "codex", "grok", "openrouter"] && SetupTeammate.all.map(\.name) == ["Claude", "ChatGPT", "Grok", "OpenRouter"], "team (onboarding-picker-1): Claude, ChatGPT, Grok and OpenRouter can all be picked, by familiar names")
        check(!SetupTeammate.all.map(\.id).contains("eve") && onboarding.contains("OpenClaw agents can be added from Teammates after setup.") && !onboarding.contains("Install for me…"), "team (onboarding-picker-1): OpenClaw is added after setup, from Teammates")
        check(!onboarding.contains("Text(\"More providers coming.\")") && !onboarding.contains("SetupCopy.coming"), "team (onboarding-picker-1): no 'coming soon' cards or lines")
        check(SetupTeammate.cards.compactMap(\.logo) == [.claude, .openAI, .grok, .openClaw], "logos: Claude, ChatGPT (OpenAI Blossom), Grok and OpenClaw each have the company's own mark; OpenRouter has none")
        check(TeammateLogo.allCases.allSatisfy { logo in [true, false].allSatisfy { dark in
            let file = logo.file(dark: dark)
            guard let data = Data(base64Encoded: file.base64) else { return false }
            return NativeScopedRoot.sha256(data) == file.sha256 && NSImage(data: data) != nil
        } }, "logos: every embedded mark decodes and matches the SHA-256 recorded from assets/logos/*/bundled")

        // MARK: 2. The picture: no empty seats, evenly spread, never on the folder
        let c = CGPoint(x: 150, y: 147)
        check(SetupWebLayout.seats(count: 0, center: c).isEmpty, "web: no teammates, no seats drawn")
        for n in 1...4 {
            let seats = SetupWebLayout.seats(count: n, center: c)
            let radii = seats.map { hypot($0.x - c.x, $0.y - c.y) }
            let pairedTop = n == 1 || abs(seats[0].y - seats[1].y) < 0.001
            let clearOfFolder = seats.allSatisfy { !(abs($0.x - c.x) < 30 && $0.y > c.y) }
            check(seats.count == n && radii.allSatisfy { abs($0 - SetupWebLayout.radius) < 0.001 } && pairedTop && seats.allSatisfy { abs($0.x - c.x) > 1 } && clearOfFolder, "web: \(n) teammate(s) no top seat or folder overlap")
        }
        check(SetupCopy.caption(teammates: ["claude", "codex"], folder: nil) == "You, Claude and ChatGPT. You can add more teammates later." && SetupCopy.caption(teammates: ["claude"], folder: "Projects") == "You and Claude. You can add more teammates later. Projects folder: Projects.", "caption: lists the team and says 'You can add more teammates later'")
        let captions = [[], ["claude"], ["claude", "codex"], ["claude", "codex", "eve"]].map { SetupCopy.caption(teammates: $0, folder: "Projects") }
        check(captions.allSatisfy { !$0.lowercased().contains("seat") && !$0.contains("room for three") }, "caption: never 'N seats open'")
        check(onboarding.contains("SetupWebLegend()") && onboarding.contains("\"Chosen, setup pending\"") && onboarding.contains("connected: Set(seats.map(\\.agent))"), "web: connected (solid, green check) is drawn differently from chosen (dashed), with a legend")
        check(onboarding.contains("UserAvatar(name: you, photo: photo, size: 64)"), "web: the middle is your photo, or your initials")
        check(SetupCopy.initials("John Smith") == "J" && SetupCopy.initials("John") == "J" && SetupCopy.initials("") == "Y", "avatar (onboarding-picker-1): the first initial as the fallback")
        do {
            AgentBriefing.folderOverride = base.appendingPathComponent("About You", isDirectory: true)
            defer { AgentBriefing.folderOverride = nil }
            let picture = NSImage(size: NSSize(width: 640, height: 400), flipped: false) { rect in NSColor.systemTeal.setFill(); rect.fill(); return true }
            let source = base.appendingPathComponent("me.png")
            try NSBitmapImageRep(data: picture.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: source)
            let model = SetupModel()
            check(model.photo == nil, "photo: none until chosen")
            try model.setPhoto(from: source)
            let saved = UserPhoto.load()?.representations.first
            check(model.photo != nil && saved?.pixelsWide == 256 && saved?.pixelsHigh == 256 && UserPhoto.url.path.hasPrefix(AgentBriefing.systemFolder.path), "photo: saved as a square 256-pixel copy in this library's About You folder")
            check(!AgentBriefing.loadProfile().markdown().contains("photo"), "photo: never written into what teammates receive")
            try model.removePhoto()
            check(model.photo == nil && UserPhoto.load() == nil, "photo: can be removed again (changeable later in Settings › About You)")
            let about = try String(contentsOfFile: "Sources/Silkwire/AboutYou.swift", encoding: .utf8)
            check(about.contains("SettingsGroup(\"Your photo\")") && about.contains("UserPhoto.save(from: url)"), "photo: Settings › About You can change or remove it")
        }

        // MARK: 3. Accounts cards
        check(SetupPrimaryInk.minimumContrast >= 4.5, "primary button: white text keeps \(String(format: "%.2f", SetupPrimaryInk.minimumContrast)):1 contrast or more in every state (≥ 4.5)")
        check(onboarding.components(separatedBy: "SetupPrimaryButtonStyle(").count - 1 >= 5 && !onboarding.contains("SetupButton(primary:"), "primary button: one reusable style on the setup window and the install sheet")
        for provider in ["claude", "codex"] {
            let tool = provider == "codex" ? "Codex" : "Claude"
            check(SetupAccountCopy.button(.notChecked, provider: provider) == "Sign in to \(tool)" && SetupAccountCopy.button(.cancelled, provider: provider) == "Sign in to \(tool)", "\(provider): the sign-in button says 'Sign in to \(tool)' every time")
            var words: [String] = []
            for status in [SetupAccountStatus.notChecked, .checking, .notInstalled, .signedOut, .signingIn("Finish in your browser."), .signedIn, .checkUnavailable, .unsupportedAccount, .cancelled, .failed("x"), .signInUnavailable("x")] {
                words.append(SetupAccountCopy.line(status, provider: provider))
                let card = SetupAccountCopy.card(status, install: .idle, provider: provider)
                words.append(card)
                let sentences = card.split(whereSeparator: { ".!?".contains($0) }).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                check(sentences.count <= 2 && card.count <= 140, "\(provider) card (\(status)): two short plain lines at most (\(card.count) characters)")
            }
            for install in [ConnectorInstallState.downloading, .running(output: "x", started: Date()), .stopping, .cancelled, .failed("boom")] {
                let card = SetupAccountCopy.card(.notInstalled, install: install, provider: provider)
                words.append(card)
                check(card.count <= 140, "\(provider) card while installing (\(install)): short")
            }
            check(words.allSatisfy { $0.range(of: #"\bapps?\b"#, options: .regularExpression) == nil }, "\(provider): no account or card wording calls \(tool) an 'app'")
            check(!words.contains { $0.contains("helper") } && !words.contains("Signed out"), "\(provider): no 'helper not installed' and no 'Signed out' label")
        }
        check(SetupAccountCopy.card(.signedIn, install: .idle, provider: "claude") == "Claude is ready to work with you.", "signed in: the instructions collapse to one line")
        check(!onboarding.contains("statusPill(") && !onboarding.contains("helperMissing") && !onboarding.contains("pill(\"Signed out\""), "accounts: the old status pills, 'Signed out' and the orange helper line are gone from setup")
        check(onboarding.contains("SetupFoldOut(expanded: fold(\"provider.\" + provider.rawValue))") && onboarding.contains("Text(ProviderRowCopy.details(provider))") && onboarding.contains("plan.writes") && onboarding.contains("plan.terms"), "connect (onboarding-picker-1): the tool and plan notes sit in Details; the install sheet keeps paths and terms")
        check(onboarding.contains("InstallConsentView(plan: plan, install: { providers.confirmInstall() }"), "connect (onboarding-picker-1): installs go through the provider layer's consent, on the same install sheet")
        let picker = (try? String(contentsOfFile: "Sources/Silkwire/TeammatePicker.swift", encoding: .utf8)) ?? ""
        check(kit.contains(".linkCursor()") && picker.contains("Link(provider.familiarName + \" ↗\", destination: provider.homepage)") && picker.contains(".linkCursor()"), "links: provider homepages, with the pointing-hand cursor")
        check(kit.components(separatedBy: ".onHover { hovering = $0").count - 1 >= 4, "buttons: primary, secondary, link and chip styles each have a hover state")

        // MARK: 4. Install confirmation sheet
        for plan in [ConnectorInstallPlan.claude, .codex(shell: "/bin/zsh")] {
            let summary = ConnectorInstallCopy.consentSummary(plan)
            let sentences = summary.split(separator: ".").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            check(sentences.count == 2 && summary.contains("\(plan.company)'s official installer for \(plan.tool)") && summary.contains("home folder") && summary.contains("no admin password"), "\(plan.tool) sheet: two plain lines")
            check(!summary.contains("http") && !summary.contains("~/") && !summary.contains("profile"), "\(plan.tool) sheet: addresses, paths and shell-profile notes aren't in the two lines")
        }
        check(ConnectorInstallCopy.consentSummary(.claude).contains("keeps itself up to date"), "Claude sheet: says it keeps itself up to date")
        check(onboarding.contains("SetupFoldOut(\"What gets installed?\", expanded: $details)") && onboarding.contains("Text(plan.url.absoluteString)") && onboarding.contains("Text(plan.shellProfile)") && onboarding.contains("ConnectorInstallCopy.noAdmin(plan) + \" \" + plan.terms"), "sheet: URL, paths, shell profile and terms are under 'What gets installed?'")
        if let sheetStart = onboarding.range(of: "struct InstallConsentView"), let fold = onboarding.range(of: "SetupFoldOut(\"What gets installed?\"", range: sheetStart.upperBound..<onboarding.endIndex), let buttons = onboarding.range(of: "Button(\"Install\", action: install)", range: sheetStart.upperBound..<onboarding.endIndex) {
            let between = String(onboarding[fold.upperBound..<buttons.lowerBound])
            check(between.contains("ScrollView") && between.contains(".frame(height: 300)") && between.contains("Rectangle().fill(SetupColors.line)"), "sheet: details scroll inside a fixed height, so Cancel and Install stay pinned and visible")
        } else { check(false, "sheet source found") }

        // MARK: 2/3. "Connections" says "Teammates" in setup and the first room
        let visible = onboarding.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("///") }.joined(separator: "\n")
        check(!visible.contains("Connections.") && !visible.contains("from Connections") && !visible.contains("in Connections"), "setup copy: no 'Connections'")
        check(SetupAccountCopy.openClaw.contains("Teammates") && !SetupAccountCopy.openClaw.contains("Connections") && SetupAccountCopy.openClawShort.contains("Teammates"), "setup copy: OpenClaw points to Teammates")
        check(ConversationStore.noTeammatesStatus.contains("Teammates") && !ConversationStore.noTeammatesStatus.contains("Connections"), "first room: the empty-team status says Teammates")

        // MARK: 5b. The onboarding Project keeps its name
        check(!onboarding.contains("My first project") && !onboarding.contains("project.name = folderURL?.lastPathComponent"), "project (onboarding-picker-1): no placeholder name; a project is named only by the person, and a folder never names it")
        check(onboarding.contains("Text(\"YOUR ROOM\")") && !onboarding.contains("Text(\"YOUR PROJECT\")"), "project (onboarding-picker-1): the setup pane shows the room, not a placeholder project")

        // MARK: 5c. Room header and sidebar agree
        check(RoomReplySummary.showsCompleted(status: RoomReplySummary.completedStatus, openAsks: 0), "header: 'All replies received' when nothing waits on you")
        check(!RoomReplySummary.showsCompleted(status: RoomReplySummary.completedStatus, openAsks: 1), "header: never 'All replies received' while a question waits on you")
        check(!RoomReplySummary.showsCompleted(status: "Turn ended.", openAsks: 0), "header: other endings don't claim every reply arrived")
        let app = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
        check(app.contains("RoomReplySummary.showsCompleted(status: state.status, openAsks: asks)") && !app.contains("if state.status == RoomReplySummary.completedStatus, let summary"), "wiring: the header uses the same open-question count as its badge")

        // MARK: 5d. Usage rows (sidebar-usage-1, Dec 2: the corner is by provider; grok-parity-1, Dec 5:
        // SpaceXSI only once Grok is known)
        let noRows = UsageRow.rows(UsageBook(), now: Date())
        check(noRows.map(\.provider.name) == ["Anthropic", "OpenAI"] && noRows.allSatisfy { $0.detail(now: Date()) == "Not reported" }, "usage: nothing reported yet, each provider's row says Not reported (no SpaceXSI before Grok connects)")
        var signedOutBook = UsageBook()
        signedOutBook.absorb(detail("claude", installed: false, status: .signedOut), at: Date(), refresh: true)
        signedOutBook.absorb(detail("codex", status: .signedOut), at: Date(), refresh: true)
        check(UsageRow.rows(signedOutBook, now: Date()).allSatisfy { !$0.reported }, "usage: tools missing or signed out show no meter (Not reported), never 0%")
        let studio = try String(contentsOfFile: "Sources/Silkwire/StudioControls.swift", encoding: .utf8)
        check(!studio.contains("\"Shown in Claude Code\"") && !studio.contains("\"Not shared\"") && studio.contains("UsageRow.rows(store.usageBook"), "usage: never 'Shown in Claude Code' or 'Not shared'; rows come from the usage book")

        // MARK: 3. Teammates: never-signed-in teammates say Finish setup
        do {
            let root = base.appendingPathComponent("finish-setup")
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            let environment = WorkspaceEnvironment(staging: true, library: root)
            let store = ConversationStore(directory: root, transportFactory: { _, _ in SilentTransport() }, environment: environment, workspaceSandbox: environment)
            store.connectionDetails = [detail("claude", status: .confirmed), detail("codex", status: .signedOut)]
            check(store.accountMarker("codex") == .finishSetup && store.accountMarker("codex").label == "Finish setup" && store.sidebarAccountAction("codex") == "Finish setup", "teammates: Codex installed but never signed in shows 'Finish setup', not 'Sign in again'")
            check(!TeammateAccountMarker.finishSetup.needsAttention && TeammateAccountMarker.finishSetup.tone == .off, "teammates: 'Finish setup' is a calm next step, not a red fault")
            check(store.accountMarker("claude") == .signedIn, "teammates: the signed-in teammate is unaffected")
            store.connectionDetails = [detail("claude", status: .confirmed), detail("codex", installed: false, status: .signedOut)]
            check(store.accountMarker("codex") == .finishSetup, "teammates: never installed and never connected also reads 'Finish setup'")
            store.conversation.identities["codex"] = ProviderIdentity(id: "synthetic-codex-session")
            store.connectionDetails = [detail("claude", status: .confirmed), detail("codex", status: .signedOut)]
            check(store.accountMarker("codex") == .needsSignIn && store.sidebarAccountAction("codex") == "Sign in again", "teammates: one that was connected here before and is now signed out still says 'Sign in again'")
        }

        // MARK: 2. Grok on a fresh synthetic library
        do {
            let root = base.appendingPathComponent("grok-fresh")
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            let environment = WorkspaceEnvironment(staging: true, library: root)
            let store = ConversationStore(directory: root, transportFactory: { _, _ in SilentTransport() }, environment: environment, workspaceSandbox: environment)
            check(store.storageError == nil && !store.preferences.grok.created && !agents.contains("grok"), "grok: a fresh library has no Grok teammate (it's created separately in Teammates)")
            check(store.accountMarker("grok") == .notSetUp, "grok: Teammates reads 'Not set up' on a fresh library")
            let source = StoreProviderSetupSource(store: store, scanner: { ProviderScan() })
            source.detect()
            source.connect(.grok)
            check(source.installConsent?.url.absoluteString == "https://x.ai/cli/install.sh" && source.installConsent?.command == "grok", "Grok setup requests consent for the official installer")
            source.declineInstall()
            check(SetupAccounts.providers.contains("grok") && !store.isTeammateAdded("grok") && source.accounts.running == nil, "Grok sign-in is supported and declining installation starts nothing")
            check(GrokConnectionSetup.signInCommand == "grok --no-auto-update login --oauth" && GrokConnectionSetup.signInPreparation.contains("signs you out of Grok in every app on this Mac") && ProviderRowCopy.line(.grok, .waitingOnYou(NativeProviderSetup.grokReplaceWarning)) == NativeProviderSetup.grokReplaceWarning, "Grok uses official OAuth with a warning before replacing a saved login")
        }

        print("\nOnboardingPolishTests: \(checks) checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
