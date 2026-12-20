import Foundation

/// A bounded, shell-free resolver shared by discovery, status, setup and transport.
/// It inspects launcher files, not desktop apps, accounts or credential storage.
enum ProviderPaths {
    enum Provider: String { case claude, codex, grok }

    struct Locations {
        var home: URL
        var path: String
        var systemBins: [String]
        var extraBins: [String]
        /// Injection also makes version-manager discovery independent of the host.
        var childDirectories: (String) -> [String]
        var isExecutable: (String) -> Bool
        /// providers-1: folders searched for ChatGPT.app, whose built-in Codex is used when no
        /// standalone codex is installed. Nil: /Applications and ~/Applications (test builds: only
        /// the synthetic home's Applications, never the Mac's).
        var appFolders: [URL]

        init(home: URL, path: String, systemBins: [String] = ["/opt/homebrew/bin", "/usr/local/bin"], extraBins: [String] = [],
             childDirectories: @escaping (String) -> [String] = ProviderPaths.childDirectories,
             isExecutable: @escaping (String) -> Bool = ProviderPaths.isExecutable, appFolders: [URL]? = nil) {
            self.home = home; self.path = path; self.systemBins = systemBins; self.extraBins = extraBins
            self.childDirectories = childDirectories; self.isExecutable = isExecutable
            #if SILKWIRE_TEST_HARNESS
            self.appFolders = appFolders ?? [home.appendingPathComponent("Applications", isDirectory: true)]
            #else
            self.appFolders = appFolders ?? [URL(fileURLWithPath: "/Applications", isDirectory: true), home.appendingPathComponent("Applications", isDirectory: true)]
            #endif
        }
        static var current: Locations {
            let environment = ProcessInfo.processInfo.environment
            var extra = [environment["NVM_BIN"], environment["FNM_MULTISHELL_PATH"].map { $0 + "/bin" }].compactMap { $0 }
            for key in ["npm_config_prefix", "NPM_CONFIG_PREFIX", "VOLTA_HOME"] {
                if let prefix = environment[key] { extra.append(prefix + "/bin") }
            }
            if let root = environment["ASDF_DATA_DIR"] { extra.append(root + "/shims") }
            if let root = environment["NVM_DIR"] {
                extra += ProviderPaths.versionBins(root + "/versions/node", children: ProviderPaths.childDirectories)
            }
            return Locations(home: FileManager.default.homeDirectoryForCurrentUser, path: environment["PATH"] ?? "", extraBins: extra)
        }
    }

    struct Discovery: Equatable {
        var executable: String?
        var status: ConnectorStatus { executable == nil ? .missing : .notChecked }
    }

    static var codex: String { executableOrMissing(.codex) }
    static var claude: String { executableOrMissing(.claude) }
    static var grok: String { executableOrMissing(.grok) }

    static func discover(_ provider: Provider, locations: Locations = .current) -> Discovery {
        let standalone = discoverStandalone(provider, locations: locations)
        // providers-1: no codex command, but ChatGPT.app ships one: use it. No separate install.
        // Its sign-in is checked by Codex itself like any codex's; ChatGPT.app's isn't assumed.
        guard standalone == nil, provider == .codex else { return Discovery(executable: standalone) }
        return Discovery(executable: chatGPTCodex(locations: locations))
    }
    /// A command found on the launcher search path only (no desktop app).
    static func discoverStandalone(_ provider: Provider, locations: Locations = .current) -> String? {
        candidates(provider, locations: locations).first(where: locations.isExecutable)
    }
    /// The Codex inside ChatGPT.app, if one of `locations.appFolders` has it.
    static func chatGPTCodex(locations: Locations = .current) -> String? {
        ProviderScan.app(named: "ChatGPT.app", ids: ProviderScan.chatGPTAppIDs, in: .init(folders: locations.appFolders))
            .flatMap { ProviderScan.bundledCodex(in: $0, isExecutable: locations.isExecutable) }
    }
    /// Legacy transport initializers require a String. A missing absolute launcher
    /// is retained as a failure path, never treated as proof of installation.
    private static func executableOrMissing(_ provider: Provider) -> String {
        let locations = Locations.current
        return discover(provider, locations: locations).executable ?? candidates(provider, locations: locations)[0]
    }
    static func candidates(_ provider: Provider, locations: Locations) -> [String] {
        bins(provider, locations: locations).map { URL(fileURLWithPath: $0).appendingPathComponent(provider.rawValue).path }
    }
    private static func bins(_ provider: Provider, locations: Locations) -> [String] {
        func home(_ suffix: String) -> String { locations.home.appendingPathComponent(suffix).path }
        // Keep existing Codex Homebrew preference; prefer Claude's native launcher.
        let native = home(".local/bin")
        // grok-parity-1: Grok's official installer (x.ai/cli/install.sh) puts grok in ~/.grok/bin
        // (GROK_BIN_DIR) and links it elsewhere only when that folder is already on PATH, which an
        // app opened from the Dock doesn't have. After the usual places, so an existing grok wins.
        let primary = provider == .claude ? [native] + locations.systemBins
            : provider == .grok ? locations.systemBins + [native, home(".grok/bin")] : locations.systemBins + [native]
        let path = locations.path.components(separatedBy: ":")
        let common = [".npm-global/bin", ".npm/bin", ".volta/bin", ".asdf/shims", ".local/share/mise/shims"].map(home)
        let managed = versionBins(home(".nvm/versions/node"), children: locations.childDirectories)
            + locations.childDirectories(home(".local/share/fnm/node-versions")).sorted().reversed().map { $0 + "/installation/bin" }
        return uniqueAbsolute(primary + path + locations.extraBins + common + managed)
    }
    private static func versionBins(_ root: String, children: (String) -> [String]) -> [String] {
        // Stable natural descending order, independent of filesystem enumeration.
        children(root).sorted { $0.compare($1, options: [.numeric, .literal], locale: Locale(identifier: "en_US_POSIX")) == .orderedDescending }.map { $0 + "/bin" }
    }
    private static func uniqueAbsolute(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.compactMap { path in
            // Empty/relative PATH entries must not accidentally search the project.
            guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
            let value = URL(fileURLWithPath: path).standardizedFileURL.path
            return seen.insert(value).inserted ? value : nil
        }
    }
    static func isExecutable(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            && !directory.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }
    private static func childDirectories(_ path: String) -> [String] {
        let root = URL(fileURLWithPath: path)
        return ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.map { $0.path }
    }
    static func firstExecutable(_ paths: [String]) -> String? { paths.first(where: isExecutable) }

    /// npm launchers use /usr/bin/env node. Include their bin directory even when
    /// LaunchServices provided only /usr/bin:/bin. Never invoke a login shell.
    static func launchPATH(executable: String? = nil, locations: Locations = .current) -> String {
        let parent = executable.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }.map { [$0] } ?? []
        return uniqueAbsolute(parent + bins(.codex, locations: locations) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
    }
}
