import AppKit
import Darwin
import Foundation

/// A destination recorded by the user. It carries no security scope or grant.
struct ProjectLocation: Codable, Equatable {
    let path: String
    private let inode: UInt64
    private let volume: String

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    var name: String { url.lastPathComponent }
    func sameDirectory(as other: ProjectLocation) -> Bool { inode == other.inode && volume == other.volume }

    var available: Bool {
        Self.identity(url).map { $0.inode == inode && $0.volume == volume } ?? false
    }

    /// Foundation may spell the system's /private paths as /tmp, /var or /etc.
    /// These system aliases have one stable spelling in saved locations.
    static func normalizedPath(_ path: String) -> String {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        for alias in ["/tmp", "/var", "/etc"] where normalized == alias || normalized.hasPrefix(alias + "/") {
            return "/private" + normalized
        }
        return normalized
    }

    private static func identity(_ url: URL) -> (inode: UInt64, volume: String)? {
        guard url.isFileURL, let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        guard String(cString: resolved) == url.path else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .volumeUUIDStringKey]),
              values.isAliasFile != true else { return nil }
        return (UInt64(info.st_ino), values.volumeUUIDString ?? String(info.st_dev))
    }

    private init(_ url: URL, identity: (inode: UInt64, volume: String)) {
        path = url.path
        inode = identity.inode
        volume = identity.volume
    }

    static func choose(_ url: URL, environment: WorkspaceEnvironment) throws -> ProjectLocation {
        guard url.isFileURL else { throw nativeFailure("Choose a folder on this Mac.") }
        let url = URL(fileURLWithPath: normalizedPath(url.path), isDirectory: true)
        let home = normalizedPath(FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path)
        let cloud = normalizedPath(WorkspaceEnvironment.iCloudDrive.path)
        if [home + "/Documents", home + "/Desktop", cloud].contains(url.path) {
            let name = url.path == cloud ? "iCloud Drive" : url.lastPathComponent
            throw nativeFailure("Choose or create a dedicated subfolder in \(name) for your projects.")
        }
        if url.path == "/" || url.path == home || (try? url.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true {
            throw nativeFailure("Choose a specific folder. A disk root or your entire home folder is too broad.")
        }
        guard environment.permitsProjectLocation(url), let identity = identity(url) else {
            throw nativeFailure("“\(url.path)” is unavailable or protected. Choose an available folder outside Silkwire’s private storage.")
        }
        return ProjectLocation(url, identity: identity)
    }

    func makeReadGrant(bookmark makeBookmark: ((URL) throws -> Data)? = nil) throws -> ProjectFolder {
        guard available else { throw nativeFailure("This folder is unavailable. Locate it again before sharing it.") }
        let bookmark = try makeBookmark?(url) ?? url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil)
        return ProjectFolder(name: limitedUTF16(name, to: 80), path: path, bookmark: bookmark, readOnlyLocation: self)
    }

    func newProjectURL(named name: String) throws -> URL {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !NativeScopedRoot.excluded(name), !name.contains("/"), !name.contains(":"), !name.contains("\\"),
              !name.lowercased().hasSuffix(".app"), !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw nativeFailure("Enter an ordinary folder name using a single path component.")
        }
        return url.appendingPathComponent(name, isDirectory: true)
    }

    @MainActor static func panel(title: String, message: String, start: URL?, canCreate: Bool) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = "Use this folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = canCreate
        panel.resolvesAliases = false
        panel.directoryURL = start
        return panel
    }

    /// Tests stand in for the person at the macOS picker: they get the configured panel and
    /// return the folder chosen (nil is Cancel). The real panel is never shown then.
    @MainActor static var testPick: ((NSOpenPanel) -> URL?)?

    @MainActor static func pick(title: String, message: String, start: URL?, canCreate: Bool) -> URL? {
        let panel = panel(title: title, message: message, start: start, canCreate: canCreate)
        if let testPick { return testPick(panel) }
        return panel.runModal() == .OK ? panel.url : nil
    }
}

enum ProjectFolderChoice: Equatable {
    case existing(ProjectLocation)
    case create(home: ProjectLocation, name: String)

    var path: String? {
        switch self {
        case .existing(let location): location.path
        case .create(let home, let name): (try? home.newProjectURL(named: name))?.path
        }
    }

    /// Why this choice can't be the project's folder, checked without creating or registering
    /// anything (first-project-folder-1): the sheet says it as soon as the folder is picked, and
    /// `register` refuses the same things at Create.
    func problem(existing: [Project], projectsHome: ProjectLocation?) -> String? {
        guard let path else {
            return "Enter a project name that can be used as a folder name."
        }
        if path == projectsHome?.path {
            return "That’s your Projects home. Choose or create a folder inside it for this project."
        }
        switch self {
        case .existing(let location):
            if existing.compactMap(\.destination).contains(where: { $0.sameDirectory(as: location) }) {
                return "This folder is already registered to a project."
            }
            if !location.available { return "The selected project folder is unavailable. Choose it again." }
        case .create(let home, _):
            if !home.available { return "Projects home is unavailable. Locate it before creating a folder." }
        }
        // Nesting one registered project inside another would share their destination tree.
        if existing.compactMap(\.destination).contains(where: {
            path == $0.path || path.hasPrefix($0.path + "/") || $0.path.hasPrefix(path + "/")
        }) { return "Choose a separate folder for this project. This path overlaps a registered project folder." }
        if case .create = self, FileManager.default.fileExists(atPath: path) {
            return "A folder with this name already exists in Projects home. Choose it with Choose folder… to use it in place."
        }
        return nil
    }

    func register(in environment: WorkspaceEnvironment, existing: [Project]) throws -> ProjectLocation {
        guard let path else { throw nativeFailure("Choose a project folder.") }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        if let problem = problem(existing: existing, projectsHome: nil) { throw nativeFailure(problem) }
        if case .create = self {
            do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
            catch let error as CocoaError where error.code == .fileWriteFileExists {
                throw nativeFailure("A folder with this name already exists in Projects home. Choose it with Choose folder… to use it in place.")
            }
        }
        return try ProjectLocation.choose(url, environment: environment)
    }
}
