import Foundation
import Combine

// Adapted from Experiments/ProjectFiles/FolioKit at f8d2db7. Silkwire supplies
// the scoped root and owns the draft; Folio retains only the browsing selection.
struct ReportSnapshot: Identifiable {
    let relativePath: String
    let bytes: Data
    var id: String { relativePath }
    var text: String { String(decoding: bytes, as: UTF8.self) }
}

struct ReportLibrary {
    static let previewLimit = 1_000_000
    static let attachmentLimit = 10_000_000
    let grant: ProjectFolder
    let environment: WorkspaceEnvironment

    func withRoot<T>(_ work: (NativeScopedRoot) throws -> T) throws -> T {
        let url = try nativeResolveProjectFolder(grant)
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard environment.permitsFolioRoot(url) else { throw nativeFailure("This Project folder is protected, linked or unavailable.") }
        return try work(NativeScopedRoot(url))
    }

    struct Entry: Identifiable, Equatable {
        let path: String
        let directory: Bool
        var id: String { path }
        var name: String { (path as NSString).lastPathComponent }
    }

    // Also keep Finder-hidden components and aliases out of Folio. The broker
    // opens every component without following links and pins the root identity.
    private func checkVisible(_ path: String, root: NativeScopedRoot) throws {
        var url = root.root
        for part in try NativeScopedRoot.components(path) {
            let extensionName = (part as NSString).pathExtension.lowercased()
            guard !["alias", "lnk", "url", "webloc"].contains(extensionName) else {
                throw nativeFailure("Shortcuts are unavailable in Folio.")
            }
            url.appendPathComponent(part)
            let flags = try url.resourceValues(forKeys: [.isHiddenKey, .isSymbolicLinkKey, .isAliasFileKey])
            guard flags.isHidden != true, flags.isSymbolicLink != true, flags.isAliasFile != true else {
                throw nativeFailure("Hidden files, links and aliases are unavailable in Folio.")
            }
        }
    }

    func entries(in directory: String) throws -> (rows: [Entry], shortened: Bool) {
        try withRoot { root in
            try checkVisible(directory, root: root)
            let listing = try root.list(directory, includeNonText: true)
            let rows = (listing["entries"] as? [[String: String]] ?? []).compactMap { row -> Entry? in
                guard let name = row["name"] else { return nil }
                let path = directory.isEmpty ? name : directory + "/" + name
                guard (try? checkVisible(path, root: root)) != nil else { return nil }
                return Entry(path: path, directory: row["kind"] == "directory")
            }
            return (rows, listing["shortened"] as? Bool == true)
        }
    }

    func read(_ path: String, attaching: Bool = false) throws -> ReportSnapshot {
        try withRoot { root in
            try checkVisible(path, root: root)
            let limit = attaching ? Self.attachmentLimit : Self.previewLimit
            let metadata = try root.metadata(path)
            guard metadata["kind"] as? String == "file", let size = (metadata["bytes"] as? NSNumber)?.int64Value else {
                throw nativeFailure("Choose a readable file.")
            }
            let limitMessage = "\(attaching ? "Attach" : "Text Preview") allows up to \(limit.formatted(.number.locale(Locale(identifier: "en_US")))) bytes."
            guard size <= limit else { throw nativeFailure(limitMessage) }
            // A UTF-16 code unit takes at most three UTF-8 bytes. Refuse any
            // larger text file before allocating it; check the exact count later.
            let textBound = Attachment.textCharacterLimit * 3
            let charMessage = "Text attachments allow up to 12,000 UTF-16 code units."
            if attaching && size > textBound { throw nativeFailure(charMessage) }
            let bytes = try root.readData(path, limit: attaching ? min(limit, textBound) : limit,
                                          sizeRefusal: attaching ? charMessage : limitMessage)
            try checkVisible(path, root: root)
            return ReportSnapshot(relativePath: path, bytes: bytes)
        }
    }

    static func isPage(_ path: String) -> Bool { ["html", "htm"].contains((path as NSString).pathExtension.lowercased()) }
}

struct FolioStart: Codable, Equatable {
    let grantID: UUID
    let rootPath: String
    var directory = ""
    var projectsHome: ProjectLocation?

    init(_ grant: ProjectFolder, directory: String = "", projectsHome: ProjectLocation? = nil) {
        grantID = grant.id
        rootPath = grant.path
        self.directory = directory
        self.projectsHome = projectsHome
    }

    func matches(_ grant: ProjectFolder) -> Bool { grant.id == grantID && grant.path == rootPath }
}

extension ProjectFolder {
    func sameReadGrant(as other: ProjectFolder) -> Bool { id == other.id && path == other.path && bookmark == other.bookmark }
}

@MainActor final class FolioModel: ObservableObject {
    @Published private(set) var grant: ProjectFolder?
    @Published private(set) var directory = ""
    @Published private(set) var entries: [ReportLibrary.Entry] = []
    @Published private(set) var selected: String?
    @Published private(set) var preview: ReportSnapshot?
    @Published private(set) var unavailable = false
    @Published var notice: String?
    private(set) var projectID: UUID?
    private(set) var start: FolioStart?

    var absolutePath: String? {
        guard let grant else { return nil }
        return directory.isEmpty ? grant.path : grant.path + "/" + directory
    }
    var canGoUp: Bool { !unavailable && directory != (start?.directory ?? "") }
    var selectedEntry: ReportLibrary.Entry? { entries.first { $0.path == selected } }

    static func folders(in project: Project?, environment: WorkspaceEnvironment) -> [ProjectFolder] {
        // Keep offline grants in the chooser. Internal source copies are never choices.
        (project?.connectedFolders ?? []).filter { environment.isUserProjectPath($0.path) }
    }

    func sync(_ project: Project?, environment: WorkspaceEnvironment, home: ProjectLocation? = nil, saved: FolioStart? = nil) {
        let folders = Self.folders(in: project, environment: environment)
        if projectID == project?.id {
            if let grant, !folders.contains(where: { $0.sameReadGrant(as: grant) }) {
                choose(nil, environment: environment)
            }
            return
        }
        projectID = project?.id
        if let saved, let folder = folders.first(where: saved.matches) {
            choose(folder, environment: environment, directory: saved.directory, home: saved.projectsHome)
            return
        }
        if saved == nil, let home {
            // Use the closest grant containing the chosen home. It can include the
            // home without being the folder displayed in Folio.
            let covering = folders.map { ($0, ProjectLocation.normalizedPath($0.path)) }
                .filter { home.path == $0.1 || home.path.hasPrefix($0.1 + "/") }
            if let (folder, path) = covering.max(by: { $0.1.count < $1.1.count }) {
                let relative = home.path == path ? "" : String(home.path.dropFirst(path.count + 1))
                choose(folder, environment: environment, directory: relative, home: home)
                return
            }
        }
        let legacy = ProjectLocation.normalizedPath(environment.projectsRoot.path)
        let fallback = saved == nil ? folders.first { ProjectLocation.normalizedPath($0.path) == legacy && (try? nativeResolveProjectFolder($0)) != nil } : nil
        choose(fallback, environment: environment)
    }

    func choose(_ folder: ProjectFolder?, environment: WorkspaceEnvironment, directory: String = "", home: ProjectLocation? = nil) {
        grant = folder
        start = folder.map { FolioStart($0, directory: directory, projectsHome: home) }
        self.directory = directory
        entries = []; selected = nil; preview = nil; notice = nil; unavailable = false
        if let folder { browse(directory, library: ReportLibrary(grant: folder, environment: environment)) }
    }

    func browse(_ path: String, library: ReportLibrary) {
        let first = start?.directory ?? ""
        guard first.isEmpty || path == first || path.hasPrefix(first + "/") else { return }
        do {
            if start?.projectsHome?.available == false { throw nativeFailure("Projects home is unavailable at this path.") }
            let listing = try library.entries(in: path)
            let oldPreview = preview
            if path != directory || !listing.rows.contains(where: { $0.path == selected }) { selected = nil; preview = nil }
            directory = path; entries = listing.rows; unavailable = false
            notice = listing.shortened ? "Showing a partial directory listing." : nil
            if let oldPreview, selected == oldPreview.relativePath { view(oldPreview.relativePath, library: library) }
        } catch {
            if directory == path {
                entries = []; selected = nil; preview = nil; unavailable = true
            }
            notice = error.localizedDescription
        }
    }

    func select(_ entry: ReportLibrary.Entry) {
        guard entries.contains(entry), selected != entry.path else { return }
        selected = entry.path
        preview = nil
        notice = nil
    }

    func view(_ path: String, library: ReportLibrary) {
        selected = path; preview = nil
        do { preview = try library.read(path); notice = nil }
        catch { notice = error.localizedDescription }
    }

    func checkAvailability(library: ReportLibrary) {
        let available = start?.projectsHome?.available != false && (try? library.withRoot { _ in true }) == true
        if unavailable == available { browse(directory, library: library) }
    }

    func attachment(library: ReportLibrary) throws -> Attachment {
        guard let selected else { throw nativeFailure("Select a file to attach.") }
        let snapshot = try library.read(selected, attaching: true)
        return try Attachment.fromTextFile(name: snapshot.relativePath, data: snapshot.bytes)
    }
}
