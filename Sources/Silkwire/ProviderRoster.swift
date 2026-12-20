import Foundation

// providers-1 (CC2, Dec 13 2026): what's on this Mac for each provider, who the person added,
// and one state per provider for the picker, the empty Teammates view (both CC1's) and Settings.
//
// The rules this file keeps:
// - Detection reads only the file system: whether a launcher file is there and an app's
//   Info.plist. It never starts a provider's tool, signs in, sends a message or reads usage.
// - Selecting a provider in a picker changes nothing here: nothing is added until the person
//   finishes (`ConversationStore.addTeammates`), and adding starts nothing either.
// - Only added teammates are checked (connections) or asked for usage, and only they are
//   listed in Settings › Teammates, Permissions and Projects.

extension SetupProvider {
    /// The library seat it becomes. OpenRouter teammates are one seat per model ("openrouter-…"),
    /// made by OpenRouter's own setup sheet, so it has no fixed seat.
    var agent: String? { self == .openRouter ? nil : rawValue }
    static func forAgent(_ agent: String) -> SetupProvider? {
        OpenRouterSeat.owns(agent) ? .openRouter : allCases.first { $0.agent == agent }
    }
}

/// What a scan found on this Mac. Paths only; nothing was run.
struct ProviderScan: Equatable {
    /// Claude Code's `claude` command (the CLI Silkwire talks to).
    var claudeCode: String?
    /// Claude.app, Anthropic's desktop app. It is not Claude Code: Silkwire can't talk to it, and
    /// its own copy of Claude Code (inside its private app data) isn't used.
    var claudeApp: URL?
    /// A standalone `codex` command (Homebrew, npm, OpenAI's installer in ~/.local/bin, …).
    var codexCLI: String?
    /// ChatGPT.app (OpenAI's desktop app, bundle ID com.openai.chat or com.openai.codex).
    var chatGPTApp: URL?
    /// The Codex command inside ChatGPT.app (Contents/Resources/codex-cli/bin/codex), when the app
    /// ships one. Silkwire can run it like a standalone codex. Whether ChatGPT.app's own sign-in
    /// counts for it is NOT assumed: it is checked by Codex's own account read like any codex.
    var chatGPTCodex: String?
    /// Grok Build's `grok` command.
    var grok: String?

    /// The codex Silkwire would run: a standalone command first, else the one in ChatGPT.app.
    var codex: String? { codexCLI ?? chatGPTCodex }

    struct Apps {
        /// Folders searched for desktop apps, in order.
        var folders: [URL]
    }

    static let claudeAppIDs: Set<String> = ["com.anthropic.claudefordesktop"]
    static let chatGPTAppIDs: Set<String> = ["com.openai.chat", "com.openai.codex"]

    /// File checks only. `locations` is the shared launcher search (`ProviderPaths`).
    static func scan(locations: ProviderPaths.Locations = .current, apps: Apps? = nil) -> ProviderScan {
        let apps = apps ?? Apps(folders: locations.appFolders)
        let chatGPT = app(named: "ChatGPT.app", ids: chatGPTAppIDs, in: apps)
        return ProviderScan(
            claudeCode: ProviderPaths.discover(.claude, locations: locations).executable,
            claudeApp: app(named: "Claude.app", ids: claudeAppIDs, in: apps),
            codexCLI: ProviderPaths.discoverStandalone(.codex, locations: locations),
            chatGPTApp: chatGPT,
            chatGPTCodex: chatGPT.flatMap { bundledCodex(in: $0, isExecutable: locations.isExecutable) },
            grok: ProviderPaths.discover(.grok, locations: locations).executable)
    }

    /// The first `name` in `apps.folders` whose Info.plist names one of `ids`.
    static func app(named name: String, ids: Set<String>, in apps: Apps) -> URL? {
        for folder in apps.folders {
            let url = folder.appendingPathComponent(name, isDirectory: true)
            if let id = bundleID(url), ids.contains(id) { return url }
        }
        return nil
    }
    /// An app's bundle ID from its Info.plist (at most 1 MB read; nothing is run).
    static func bundleID(_ app: URL) -> String? {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = boundedRead(plist, limit: 1_048_576),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return values["CFBundleIdentifier"] as? String
    }
    /// ChatGPT.app's Codex: the package manifest must say it's Codex with the usual entry point,
    /// and the entry point must be an executable file inside the app.
    static func bundledCodex(in app: URL, isExecutable: (String) -> Bool = ProviderPaths.isExecutable) -> String? {
        let root = app.appendingPathComponent("Contents/Resources/codex-cli", isDirectory: true)
        guard let data = boundedRead(root.appendingPathComponent("codex-package.json"), limit: 64_000),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              manifest["variant"] as? String == "codex", manifest["entrypoint"] as? String == "bin/codex" else { return nil }
        let entry = root.appendingPathComponent("bin/codex").standardizedFileURL.path
        guard entry.hasPrefix(app.standardizedFileURL.path + "/"), isExecutable(entry) else { return nil }
        return entry
    }
    private static func boundedRead(_ url: URL, limit: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }
}

/// What a scan found for one provider, in words a picker can show.
enum ProviderFinding: Equatable {
    /// Claude Code (`claude`) is installed.
    case claudeCode
    /// Only Claude.app: Claude Code still needs installing. Silkwire installs it (Anthropic's own
    /// installer, inside Silkwire, no Homebrew).
    case claudeAppOnly
    /// A standalone codex command.
    case codexCLI
    /// ChatGPT.app with its built-in Codex, and no standalone codex. No separate install is needed;
    /// its sign-in is checked separately (not assumed from ChatGPT.app's).
    case chatGPTAppCodex
    /// ChatGPT.app without a Codex inside, and no codex command.
    case chatGPTAppOnly
    case grok
    var label: String {
        switch self {
        case .claudeCode: return "Claude Code found"
        case .claudeAppOnly: return "Claude app found · Claude Code not installed yet"
        case .codexCLI: return "Codex found"
        case .chatGPTAppCodex: return "ChatGPT app found · Codex included"
        case .chatGPTAppOnly: return "ChatGPT app found · Codex not installed yet"
        case .grok: return "Grok found"
        }
    }
}

/// The words a `.setupNeeded` state carries (the provider layer's, per the shared interface).
enum SetupNeedWords {
    static let install = "Not installed"
    static let signIn = "Needs sign-in"
    static let otherAccountType = "Signed in with an API key · sign in with your account instead"
    static let openRouterKey = "Needs a key and a model"
}

enum ProviderRoster {
    /// What the scan says for a provider that isn't added. Nil: nothing found.
    static func finding(_ provider: SetupProvider, scan: ProviderScan) -> ProviderFinding? {
        switch provider {
        case .claude: return scan.claudeCode != nil ? .claudeCode : scan.claudeApp != nil ? .claudeAppOnly : nil
        case .chatGPT:
            if scan.codexCLI != nil { return .codexCLI }
            if scan.chatGPTCodex != nil { return .chatGPTAppCodex }
            return scan.chatGPTApp != nil ? .chatGPTAppOnly : nil
        case .grok: return scan.grok != nil ? .grok : nil
        case .openRouter: return nil // a key lives in Silkwire's Keychain item per teammate, never on the Mac at large
        }
    }

    /// One provider's state. Pure: everything comes in as arguments.
    /// - `seats`: its seats on this library's list (empty: not added).
    /// - `reading`: the latest account reading, only ever taken for added teammates.
    /// - `everConnected`: a room of this library once had a session with it (prior sign-in).
    /// - `openRouterReady`: OpenRouter only: some OpenRouter teammate has a saved key and model.
    static func state(_ provider: SetupProvider, scan: ProviderScan, seats: [ProviderSeat], reading: ConnectorStatus?,
                      everConnected: Bool, openRouterReady: Bool = false) -> ProviderSetupState {
        guard !seats.isEmpty else { return finding(provider, scan: scan).map { .found(note: $0.label) } ?? .notFound }
        if provider == .openRouter { return openRouterReady ? .ready(seats) : .setupNeeded(seats, SetupNeedWords.openRouterKey) }
        let installed: Bool = {
            switch provider {
            case .claude: return scan.claudeCode != nil
            case .chatGPT: return scan.codex != nil
            case .grok: return scan.grok != nil
            case .openRouter: return true
            }
        }()
        switch reading {
        case .confirmed?: return .ready(seats)
        case .missing?: return installed ? .added(seats) : .setupNeeded(seats, SetupNeedWords.install)
        case .signedOut?: return everConnected ? .reconnectNeeded(seats) : .setupNeeded(seats, SetupNeedWords.signIn)
        case .unsupportedAccount?: return .setupNeeded(seats, SetupNeedWords.otherAccountType)
        case .unavailable?, .notChecked?, nil: return installed ? .added(seats) : .setupNeeded(seats, SetupNeedWords.install)
        }
    }
}
