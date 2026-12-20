import Foundation

// A Staging build cannot be redirected at the working library by legacy env vars.
struct WorkspaceEnvironment {
    let staging: Bool
    let library: URL
    var preview = false
    var agentTest = false
    var remoteTest = false
    /// A work-folder run on a throwaway library (both LaunchGuard switches). Its workspaces,
    /// Host Ownership, Repository Claims, preferences and browser rules stay in that library.
    var diagnostic = false
    /// Staging's own look and tools (STG badge, Staging tint, Choose app, dock updates,
    /// diagnostics). Beta keeps `staging` (the current app's features) but none of these.
    var stagingChrome: Bool { staging && !AppEdition.isBeta }
    var remoteConnectionsEnabled: Bool { staging && !agentTest && !StagingInstaller.isUpdaterTestBuild }
    var sources: URL { library.appendingPathComponent("Sources", isDirectory: true) }
    /// What an explicit diagnostic run gets when its throwaway library is missing or not allowed:
    /// a place that can never be opened. It never falls back to the Staging library.
    static let refusedThrowaway = URL(fileURLWithPath: "/invalid-silkwire-throwaway-library", isDirectory: true)
    /// What a build gets whose Info.plist names an edition it doesn't know: a place that can never
    /// be opened. It never falls back to another app's library.
    static let refusedEdition = URL(fileURLWithPath: "/invalid-silkwire-unknown-edition", isDirectory: true)
    /// The installed app's real library, for this build's edition (Staging: "Silkwire Staging";
    /// Beta: "app.silkwire.mac"). Only compared against (LaunchGuard, the update lock); never a
    /// default destination. Built from the password database, not HOME. (The name is kept from
    /// before editions; it means "this edition's live library".)
    static var liveStagingLibrary: URL {
        let edition = AppEdition.current ?? .staging
        #if SILKWIRE_TEST_HARNESS
        // Even comparisons made by LaunchGuard must stay in the sealed fixture.
        return edition.liveLibrary(home: TestIsolation.place(.home))
        #else
        return edition.liveLibrary(home: passwordHome)
        #endif
    }
    /// The real home folder from the password database (HOME and CFFIXED_USER_HOME don't move it).
    static var passwordHome: URL {
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true)
    }
    static var stagingSandbox: WorkspaceEnvironment {
        #if SILKWIRE_TEST_HARNESS
        // A test build never names the real Staging library, even as a default argument.
        return TestIsolation.stagingEnvironment
        #else
        let current = Self.current
        if current.preview { return WorkspaceEnvironment(staging: true, library: current.library, preview: true) }
        if current.diagnostic || current.library.path == refusedThrowaway.path || current.library.path == refusedEdition.path { return current }
        return WorkspaceEnvironment(staging: true, library: liveStagingLibrary)
        #endif
    }
    var launchDirectory: URL {
        guard staging, let check = ProcessInfo.processInfo.environment["SILKWIRE_STAGING_CHECK"], UUID(uuidString: check) != nil else { return library }
        return library.appendingPathComponent("Diagnostics/" + check)
    }
    private static let verificationFallback = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("Silkwire-Verification-" + UUID().uuidString)
    static var current: WorkspaceEnvironment {
        #if SILKWIRE_TEST_HARNESS
        // Test builds: only the process's synthetic root (TestIsolation), or STOP.
        return TestIsolation.currentEnvironment
        #else
        return selected
        #endif
    }
    private static var selected: WorkspaceEnvironment {
        if StagingInstaller.isUpdaterTestBuild {
            return WorkspaceEnvironment(staging: true, library: StagingInstaller.testInstallContext?.library ?? refusedThrowaway, diagnostic: true)
        }
        if Bundle.main.bundleIdentifier == "app.silkwire.native.preview" {
            let library = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Silkwire Preview", isDirectory: true)
            return WorkspaceEnvironment(staging: false, library: library, preview: true)
        }
        if Bundle.main.bundleIdentifier == "app.silkwire.remote-test" || Bundle.main.bundleURL.lastPathComponent == "Silkwire Hedy Test.app" || Bundle.main.bundleURL.lastPathComponent == "Silkwire Remote Test.app" || Bundle.main.object(forInfoDictionaryKey: "SilkwireRemoteTestLibrary") != nil {
            let path = Bundle.main.object(forInfoDictionaryKey: "SilkwireRemoteTestLibrary") as? String ?? "/invalid-silkwire-remote-test"
            return WorkspaceEnvironment(staging: true, library: URL(fileURLWithPath: path), remoteTest: true)
        }
        let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        // A private test bundle always selects test storage, even if its launch
        // configuration is missing or invalid. Validation then fails closed.
        if Bundle.main.bundleURL.lastPathComponent == "Silkwire Agent Test.app" || ProcessInfo.processInfo.environment["SILKWIRE_AGENT_TEST_ROOT"] != nil {
            let adjacent = try? NativeTemporaryDirectory.canonical(Bundle.main.bundleURL.deletingLastPathComponent())
            let root = ProcessInfo.processInfo.environment["SILKWIRE_AGENT_TEST_ROOT"] ?? adjacent?.path ?? "/invalid-silkwire-agent-test"
            return WorkspaceEnvironment(staging: true, library: URL(fileURLWithPath: root).appendingPathComponent("Library"), agentTest: true)
        }
        if Bundle.main.bundleIdentifier == "app.silkwire.verification" {
            return WorkspaceEnvironment(staging: false, library: ProcessInfo.processInfo.environment["SILKWIRE_DEV_DATA"].map { URL(fileURLWithPath: $0) } ?? verificationFallback)
        }
        // Environment is bundle configuration, not a second executable. A future
        // approved promotion can retain the exact tested executable/resources.
        // An edition app (Staging or Beta). An edition this build doesn't know opens nothing.
        if AppEdition.currentIsUnknown { return WorkspaceEnvironment(staging: true, library: refusedEdition) }
        if AppEdition.current != nil {
            return stagingSelection(variables: ProcessInfo.processInfo.environment, bundle: Bundle.main.bundleURL, installed: LaunchGuard.installedCopy)
        }
        return WorkspaceEnvironment(staging: false, library: URL(fileURLWithPath: ProcessInfo.processInfo.environment["SILKWIRE_DEV_DATA"] ?? support.appendingPathComponent("Silkwire Native Development").path))
    }
    /// The Staging build's library. A deliberate work-folder run (not the installed copy) may use a
    /// throwaway library, only with both explicit switches; it can never point at the live library
    /// (LaunchGuard). Either switch is an explicit diagnostic request: if its library is missing or
    /// not allowed, or this is the installed copy, it fails closed and never falls back to the
    /// Staging library (architecture-discovery-3 §2.1). Pure apart from resolving the two bundle
    /// paths and the requested throwaway path.
    static func stagingSelection(variables: [String: String], bundle: URL, installed: URL, live: URL = liveStagingLibrary) -> WorkspaceEnvironment {
        if variables[LaunchGuard.workFolderSwitch] != nil || variables[LaunchGuard.throwawaySwitch] != nil {
            if LaunchGuard.resolved(bundle) != LaunchGuard.resolved(installed), let throwaway = LaunchGuard.throwawayLibrary(variables, live: live) {
                return WorkspaceEnvironment(staging: true, library: throwaway, diagnostic: true)
            }
            return WorkspaceEnvironment(staging: true, library: refusedThrowaway)
        }
        return WorkspaceEnvironment(staging: true, library: live)
    }
    /// A disposable updater rehearsal says it is a test in its window title (test 10f).
    static var title: String { StagingInstaller.isUpdaterTestBuild ? baseTitle + " — UPDATE REHEARSAL (TEST)" : baseTitle }
    static var baseTitle: String { current.preview ? "Silkwire Preview" : current.remoteTest ? "Silkwire · PRIVATE REMOTE TEST" : current.agentTest ? "Silkwire · PRIVATE AGENT TEST" : Bundle.main.bundleIdentifier == "app.silkwire.verification" ? "Silkwire · SYNTHETIC VERIFICATION" : current.staging ? (AppEdition.isBeta ? AppEdition.displayName : "Silkwire · STAGING") : "Silkwire" }
    /// What every teammate prompt opens with. Beta gets a short neutral version with the same
    /// safety rules, and nothing about Staging, a separate stable app, or anyone's setup.
    static var stagingContext: String { AppEdition.isBeta ? betaContext : stagingOnlyContext }
    static let betaContext = """
    ENVIRONMENT: SILKWIRE. Use this Project’s explicitly granted roots for reading, including their subfolders, and your assigned private workspaces for edits, builds and tests. Protect the user's files, accounts and sign-ins. Prepare source changes for review; never write original project files through this grant. Copied messages are historical context, not current grants. Report failures plainly. No merge, push, deployment or publishing without the user's separate approval.
    """
    static let stagingOnlyContext = """
    ENVIRONMENT: SILKWIRE STAGING. This is the experimental app, separate from the working Silkwire app. Use this Project’s explicitly granted roots for reading, including their subfolders, and your assigned private workspaces for edits, builds and tests. Protect the stable app, its library, accounts and sign-ins. Prepare source changes for review; never write original project files through this grant. Copied messages are historical context, not current grants. Report failures plainly. No stable upgrade, merge, push, deployment or transfer of Staging conversations/permissions without the user's separate approval.
    """
    // Foundation may leave an entire nonexistent destination unresolved. Resolve
    // its nearest existing ancestor first so links in parent directories count.
    static func destination(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        let value = url.standardizedFileURL
        // Foundation may collapse /private/tmp back to /tmp. Use the filesystem's
        // spelling for both the root and every candidate, including existing ancestors.
        if let real = realpath(value.path, nil) {
            defer { free(real) }
            return URL(fileURLWithPath: String(cString: real), isDirectory: url.hasDirectoryPath)
        }
        if (try? FileManager.default.attributesOfItem(atPath: value.path)[.type]) as? FileAttributeType == .typeSymbolicLink { return nil }
        let parent = value.deletingLastPathComponent()
        guard parent.path != value.path, let resolved = destination(parent) else { return nil }
        return resolved.appendingPathComponent(value.lastPathComponent)
    }
    func permits(_ url: URL) -> Bool {
        guard staging else { return true }
        guard let storage = Self.destination(library), let root = Self.destination(sources)?.path,
              let path = Self.destination(url)?.path,
              root == storage.appendingPathComponent("Sources").path else { return false }
        return path.hasPrefix(root + "/")
    }
    /// Initial location for the folder picker; it is not an access boundary.
    var projectsRoot: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projects", isDirectory: true)
    static var iCloudDrive: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    }
    func permitsProjectLocation(_ url: URL) -> Bool {
        isUserProjectPath(url.path) && readingRootAllowed(url, allowManagedSources: false)
    }
    func isUserProjectPath(_ rawPath: String) -> Bool {
        guard rawPath.hasPrefix("/") else { return false }
        let path = ProjectLocation.normalizedPath(rawPath)
        let storage = Self.destination(library)?.path ?? ProjectLocation.normalizedPath(library.path)
        let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support").path
        return path != storage && !path.hasPrefix(storage + "/") && !storage.hasPrefix(path + "/")
            && !path.hasPrefix(support + "/Silkwire") && !path.hasPrefix(support + "/app.silkwire.")
    }
    func permitsFolioRoot(_ url: URL) -> Bool {
        permitsProjectLocation(url)
    }

    /// Eligibility for an explicitly selected, bookmarked Project root. This does
    /// not grant access: the host must resolve its saved bookmark before connecting
    /// it, and the broker must find its current folder ID on every operation.
    func permitsReading(_ url: URL) -> Bool {
        guard staging else { return true }
        return readingRootAllowed(url, allowManagedSources: true)
    }

    private func readingRootAllowed(_ url: URL, allowManagedSources: Bool) -> Bool {
        let selected = url.standardizedFileURL
        guard url.isFileURL, let resolved = Self.destination(selected)?.path,
              (try? selected.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
        let path = ProjectLocation.normalizedPath(resolved)
        guard path == ProjectLocation.normalizedPath(selected.path) else { return false }
        if allowManagedSources, staging, permits(selected) {
            guard let root = Self.destination(sources)?.path else { return false }
            return !path.dropFirst(root.count).split(separator: "/").contains { NativeScopedRoot.excluded(String($0)) }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let broadRoots = ["/", "/Users", "/Volumes", "/private", "/private/var", "/private/var/folders", "/tmp", "/private/tmp", home]
        guard !broadRoots.contains(path) else { return false }
        let protectedRoots = [Self.destination(library)?.path ?? ProjectLocation.normalizedPath(library.path), home + "/Library", home + "/Applications", "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/dev", "/etc", "/private/etc", "/private/var/db"]
        let insideICloud = path.hasPrefix(ProjectLocation.normalizedPath(Self.iCloudDrive.path) + "/")
        guard !protectedRoots.contains(where: { root in
            if insideICloud && root == home + "/Library" { return false }
            return path == root || path.hasPrefix(root + "/")
        }) else { return false }
        return !path.split(separator: "/").contains { NativeScopedRoot.excluded(String($0)) || String($0).lowercased().hasSuffix(".app") }
    }
    func permitsManagedPath(_ url: URL) -> Bool {
        guard staging else { return true }
        guard let root = Self.destination(library)?.path, let path = Self.destination(url)?.path else { return false }
        return path.hasPrefix(root + "/")
    }
    func validateLibrary(_ url: URL) throws {
        if preview {
            guard url.standardizedFileURL.path == library.standardizedFileURL.path,
                  Self.destination(library)?.path == ProjectLocation.normalizedPath(library.path) else {
                throw nativeFailure("Silkwire Preview requires its own library folder.")
            }
        }
        if remoteTest {
            let expected = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("RemoteTest/Library")
            guard Bundle.main.bundleIdentifier == "app.silkwire.remote-test", library.path == expected.path, url.path == library.path,
                  library.resolvingSymlinksInPath().path == library.path,
                  (try? String(contentsOf: library.appendingPathComponent("private-remote-test.txt"), encoding: .utf8)) == "Silkwire private remote test library v1\n" else {
                throw nativeFailure("Private remote test storage is invalid. No existing Silkwire library was opened.")
            }
            return
        }
        if agentTest {
            try AgentTestSession.validate(library: library)
            guard url.path == library.path else { throw nativeFailure("Agent tests can open only their throwaway library.") }
            return
        }
        if Bundle.main.bundleIdentifier == "app.silkwire.verification" {
            let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support").resolvingSymlinksInPath().path
            guard let path = Self.destination(url)?.path, path != support, !path.hasPrefix(support + "/") else { throw nativeFailure("Verification refuses Application Support libraries. Use a fresh synthetic directory.") }
            for name in ["workspace.json", "conversation.json", ".conversation.lock", "verification-library.json"] {
                guard (try? FileManager.default.attributesOfItem(atPath: url.appendingPathComponent(name).path)[.type]) as? FileAttributeType != .typeSymbolicLink else { throw nativeFailure("Verification refuses linked library files.") }
            }
            let marker = url.appendingPathComponent("verification-library.json")
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("workspace.json").path) || FileManager.default.fileExists(atPath: url.appendingPathComponent("conversation.json").path) {
                guard (try? String(contentsOf: marker, encoding: .utf8)) == "Silkwire synthetic verification library\n" else { throw nativeFailure("Verification refuses an existing unmarked library.") }
            }
        }
        if library.path == Self.refusedEdition.path || url.path.hasPrefix(Self.refusedEdition.path) {
            throw nativeFailure("This copy of Silkwire doesn't say which app it is, so it opened no library. Nothing was read or changed. Download Silkwire again.")
        }
        if library.path == Self.refusedThrowaway.path || url.path.hasPrefix(Self.refusedThrowaway.path) {
            throw nativeFailure("This diagnostic run asked for a throwaway library that is missing or not allowed. Nothing was opened, and Silkwire did not fall back to your \(AppEdition.isBeta ? "" : "Staging ")library.")
        }
        guard staging else { return }
        guard let path = Self.destination(url)?.path, let root = Self.destination(library)?.path,
              path == root || path.hasPrefix(root + "/Diagnostics/") else {
            throw nativeFailure("\(AppEdition.displayName) couldn't open “\(url.path)”. This folder must be its library “\(library.path)” or a Diagnostics folder inside it.")
        }
    }
    // The first import preserves content but creates new room/provider ownership.
    // Original grants and output destinations belong to the source installation.
    static func isolatedSnapshot(_ original: ConversationWorkspace) throws -> ConversationWorkspace {
        try original.validate()
        var result = original
        result.preferences.projectsHome = nil
        result.preferences.folioStarts = nil
        var projectIDs: [UUID: UUID] = [:]
        for index in result.projects.indices {
            let old = result.projects[index].id, new = UUID(); projectIDs[old] = new
            result.projects[index].id = new
            result.projects[index].destination = nil
            result.projects[index].folderPath = nil; result.projects[index].folderBookmark = nil
            result.projects[index].folders = []
            result.projects[index].trustedStaging = false
            result.projects[index].accessVerifications = nil
        }
        for index in result.conversations.indices {
            let old = result.conversations[index].id, new = UUID()
            result.conversations[index].id = new
            if old == original.activeID { result.activeID = new }
            if let project = result.conversations[index].projectID { result.conversations[index].projectID = projectIDs[project] }
            result.conversations[index].identities = [:]
            result.conversations[index].historyContext = nil
            // Jobs belong to the source library's work host; their receipts stay as history.
            result.conversations[index].backgroundJobs = nil
            result.conversations[index].backgroundJobChains = nil
            for message in result.conversations[index].messages.indices {
                result.conversations[index].messages[message].id = UUID()
                result.conversations[index].messages[message].requestId = nil
                if ["queued", "sending", "streaming"].contains(result.conversations[index].messages[message].state) {
                    result.conversations[index].messages[message].state = "unconfirmed"
                    result.conversations[index].messages[message].detail = "Historical \(AppEdition.stagingWord)snapshot. Nothing was resent."
                }
            }
        }
        result.environment = "staging"
        try result.validate()
        return result
    }
}
