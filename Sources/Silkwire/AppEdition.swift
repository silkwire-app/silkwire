import Foundation

/// Which app this build is. Inside, both editions keep `WorkspaceEnvironment.staging == true`
/// (that switch means "the current app": SQLite, Workbench, Folio, Ariadne, computer control).
/// The edition only decides identity: bundle ID, library, caches, keychain items, update channel
/// and the words people see. It is read from the signed Info.plist (`SilkwireEdition`).
///
/// Permanent parts of Beta (bundle ID, library and caches folders, keychain services, feed)
/// contain neither "Beta" nor "Staging", so the app can later be renamed "Silkwire" and keep
/// everything. Only the display name and app file name may change.
enum AppEdition: String, CaseIterable, Sendable {
    case staging
    case beta

    static let infoKey = "SilkwireEdition"

    /// What a bundle's Info.plist says it is. A Staging bundle from before editions existed
    /// carries `SilkwireEnvironment = staging` (or the Staging ID) and no edition key: it is
    /// Staging. A present but unknown edition is nil, and nil never falls back to any library.
    static func of(_ info: [String: Any]?) -> AppEdition?? {
        guard let info else { return .some(nil) }
        if let raw = info[infoKey] {
            guard let text = raw as? String, let edition = AppEdition(rawValue: text) else { return .some(nil) }
            return .some(edition)
        }
        if info["CFBundleIdentifier"] as? String == AppEdition.staging.bundleIdentifier
            || info["CFBundleIdentifier"] as? String == AppEdition.staging.updaterTestIdentifier
            || info["SilkwireEnvironment"] as? String == "staging" { return .some(.staging) }
        // No edition at all: not an edition app (Dev, Preview, Verification, private tests).
        return nil
    }

    /// This process's edition. The installer helper is built for one edition (build.swift
    /// passes SILKWIRE_HELPER_BETA): it runs outside the bundle, so it has no Info.plist.
    static var current: AppEdition? {
        #if SILKWIRE_INSTALLER_HELPER
        #if SILKWIRE_HELPER_BETA
        return .beta
        #else
        return .staging
        #endif
        #else
        return currentFromBundle ?? nil
        #endif
    }
    /// .some(nil): the bundle names an edition this build doesn't know. Fail closed.
    /// nil: no edition at all (not an edition app).
    static var currentFromBundle: AppEdition?? {
        #if SILKWIRE_TEST_HARNESS
        // Test builds choose explicitly; the default is Staging, as before editions.
        return .some(TestEdition.selected)
        #else
        return of(Bundle.main.infoDictionary)
        #endif
    }
    /// True when the bundle names an edition this build doesn't know (or an unreadable one).
    static var currentIsUnknown: Bool {
        if case .some(.none) = currentFromBundle { return true }
        return false
    }
    static var isBeta: Bool { current == .beta }

    var bundleIdentifier: String { self == .staging ? "app.silkwire.staging" : "app.silkwire.mac" }
    var updaterTestIdentifier: String { bundleIdentifier + ".updater-test" }
    /// The update helper inside the app (Contents/Helpers). Beta's name says nothing of Staging.
    var helperName: String { self == .staging ? "silkwire-staging-installer" : "silkwire-update-helper" }
    /// The default name people see. Beta's may change later (the rename keeps the library).
    var defaultDisplayName: String { self == .staging ? "Silkwire Staging" : "Silkwire Beta" }
    /// The library folder name under ~/Library/Application Support.
    var libraryFolderName: String { self == .staging ? "Silkwire Staging" : "app.silkwire.mac" }
    /// The caches folder name under ~/Library/Caches.
    var cachesFolderName: String { bundleIdentifier }
    var openRouterService: String { self == .staging ? "app.silkwire.openrouter.staging.v1" : "app.silkwire.mac.openrouter.v1" }
    var openClawService: String { self == .staging ? "app.silkwire.remote-openclaw.staging.v1" : "app.silkwire.mac.remote-openclaw.v1" }
    /// Sparkle channel prefix. One feed can carry Staging, Beta and (later) other channels:
    /// an app only accepts items on its own channel and library format.
    var channelPrefix: String { self == .staging ? "" : "mac-" }
    /// Where update backups, receipts and the install lock live. Staging keeps its folder beside
    /// the app in /Applications; Beta keeps its own outside the library and outside /Applications.
    func backupsFolder(applications: URL, home: URL) -> URL {
        switch self {
        case .staging: return applications.appendingPathComponent("Silkwire Staging Backups", isDirectory: true)
        case .beta:
            // A test install (applications folder inside a fixture) keeps it inside the fixture.
            if applications.standardizedFileURL.path == StagingInstaller.installApplications.standardizedFileURL.path {
                return home.appendingPathComponent("Library/Application Support/app.silkwire.mac Updates", isDirectory: true)
            }
            return applications.deletingLastPathComponent().appendingPathComponent("Updates", isDirectory: true)
        }
    }

    /// The name of this edition's installed app file, without ".app". Staging's never changes.
    /// Beta's is its display name, so a later "Silkwire.app" is still the installed copy.
    static var appFileName: String {
        guard let edition = current else { return "Silkwire" }
        #if SILKWIRE_INSTALLER_HELPER
        return edition.defaultDisplayName
        #else
        if edition == .staging { return edition.defaultDisplayName }
        // Sparkle installs an update in place, so after a rename ("Silkwire Beta" to "Silkwire") the
        // installed copy keeps its old file name. A Beta running from an Applications folder is
        // that installed copy, whatever its file is called (beta job 1, test 3).
        let running = Bundle.main.bundleURL
        if running.pathExtension == "app", running.deletingLastPathComponent().lastPathComponent == "Applications" {
            return running.deletingPathExtension().lastPathComponent
        }
        let shown = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
        return (shown?.isEmpty == false ? shown : nil) ?? edition.defaultDisplayName
        #endif
    }
    /// The app's name in sentences people read ("Silkwire Staging", "Silkwire Beta").
    static var displayName: String {
        #if SILKWIRE_INSTALLER_HELPER
        return (current ?? .staging).defaultDisplayName
        #else
        guard let edition = current else { return "Silkwire" }
        if edition == .staging { return edition.defaultDisplayName }
        let shown = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
        return (shown?.isEmpty == false ? shown : nil) ?? edition.defaultDisplayName
        #endif
    }
    /// Words for sentences people and teammates read. Staging keeps its exact old wording;
    /// Beta never says "Staging".
    static var stagingWord: String { isBeta ? "" : "Staging " }
    static var appWord: String { isBeta ? "Silkwire" : "Staging" }
    static var trustedName: String { isBeta ? "Private workspaces" : "Trusted Staging" }
    static var trustedLower: String { isBeta ? "private workspaces" : "trusted Staging" }
    static var trustedPrompt: String { isBeta ? "PRIVATE WORKSPACE" : "TRUSTED STAGING" }
    static var stagingWork: String { isBeta ? "Private work" : "Staging work" }
    /// The live library of an edition, from the password database (never HOME).
    func liveLibrary(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support", isDirectory: true).appendingPathComponent(libraryFolderName, isDirectory: true)
    }
}

#if SILKWIRE_TEST_HARNESS
/// Test builds: which edition `AppEdition.current` answers. Default Staging, as before editions.
enum TestEdition {
    nonisolated(unsafe) static var selected: AppEdition? = .staging
}
#endif
