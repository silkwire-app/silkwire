import Foundation
import UniformTypeIdentifiers

/// Ariadne's folder preview (Ariadne 2, Jason, Dec 5: "local files are a must for development").
///
/// Jason picks a folder with Open Folder…; Ariadne shows its index.html in a page of its own, at an
/// address only that page can reach: `ariadne-folder://<random>/`. Every file comes through
/// Ariadne's own handler (`AriadneFolderHandler`), never a network port, and only from inside that
/// folder. A typed or linked `file://` address is still refused, as before.
///
/// The rules here never start WebKit, so tests can check them anywhere:
/// - `lookup` turns a requested address into a file inside the folder, or a refusal. The query and
///   fragment are dropped (so `?v=2` still finds the file), the path is percent-decoded exactly once,
///   and anything that would leave the folder is refused: `..`, an absolute path, a symlink or a
///   Finder alias pointing outside, a hidden name (`.env`, `.git`). Hidden names are checked twice:
///   in the address, and in the real path it leads to below the folder (a link named config.js
///   that leads to .env is refused). A Finder alias is refused, never followed.
/// - `openFile` opens the file found without following a symlink, and checks the opened file is
///   still inside the folder with no hidden name below it, so a swap after the check is refused too.
/// - `mimeType` gives each kind of file the type browsers expect (JavaScript as text/javascript).
enum AriadneFolder {
    /// The scheme of a folder's address. Only the folder preview's own page knows it: the browsing
    /// page refuses it (`Ariadne.route`), so websites can't reach a folder.
    static let scheme = "ariadne-folder"
    /// The open folder, as a security-scoped bookmark: kept only while a folder is open, so the folder
    /// reopens after a relaunch. Closing the folder forgets it.
    static let bookmarkKey = "ariadne.folder.v1"
    /// The open folder's name, for the "pick it again" notice when the bookmark stops working.
    static let nameKey = "ariadne.folderName.v1"

    static func isFolderAddress(_ url: URL?) -> Bool { url?.scheme?.lowercased() == scheme }

    /// What a requested address in the folder gets.
    enum Lookup: Equatable {
        /// A file inside the folder: its real path (symlinks inside the folder resolved).
        case file(String)
        /// The folder's own address, and it has no index.html.
        case missingIndex
        /// A folder inside the folder asked for without its closing "/": its address with one.
        case addSlash(String)
        /// Nothing there, inside the folder.
        case notFound
        /// An address that tries to leave the folder, or names something Ariadne doesn't serve, and why.
        case refused(String)
    }

    static let refusedOutside = "That address leaves the folder."
    static let refusedHidden = "Hidden files (names starting with a dot) aren't served."
    static let refusedUnreadable = "That isn't a readable address in the folder."

    /// The canonical path of a folder: every symlink resolved, as the kernel sees it. nil when it
    /// can't be read (moved, deleted, or no permission).
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func isInside(_ path: String, root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Whether a real path inside the folder has a hidden name (one starting with a dot: `.env`,
    /// `.git`, `.ssh`) anywhere below the folder Jason picked. Only the names below the folder count:
    /// the folder itself and its parents may be hidden (a project in `~/Projects/x/.worktrees/y`).
    /// A path that isn't inside the folder counts as hidden, so it's never served either way.
    static func hasHiddenName(_ path: String, below root: String) -> Bool {
        // Compared as bytes: as Swift characters, a "/" can join the character before it (U+0600
        // then "/" is one character), which would hide the name after it.
        let path = Array(path.utf8), root = Array(root.utf8)
        let slash = UInt8(ascii: "/"), dot = UInt8(ascii: ".")
        guard path.starts(with: root) else { return true }
        guard path.count > root.count else { return false }
        guard root.last == slash || path[root.count] == slash else { return true }
        return path[root.count...].split(separator: slash).contains { $0.first == dot }
    }

    /// The file a request names. `root` is the folder's real path (`realPath`), taken when it opened.
    static func lookup(_ url: URL, root: String) -> Lookup {
        // The query (?v=2) and the fragment (#x) are not part of the file's name.
        guard let encoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath else { return .refused(refusedUnreadable) }
        return lookup(percentEncodedPath: encoded, root: root)
    }

    static func lookup(percentEncodedPath encoded: String, root: String) -> Lookup {
        // Decoded exactly once: "%252e%252e" stays the name "%2e%2e", never becomes "..".
        guard let decoded = (encoded.isEmpty ? "/" : encoded).removingPercentEncoding else { return .refused(refusedUnreadable) }
        guard decoded.hasPrefix("/"), !decoded.contains("\0") else { return .refused(refusedUnreadable) }
        let relative = String(decoded.dropFirst())
        // "//etc/hosts", or "/%2Fetc%2Fhosts" decoded: an absolute path, not a name in the folder.
        if relative.hasPrefix("/") { return .refused(refusedOutside) }
        let wantsFolder = relative.isEmpty || relative.hasSuffix("/")
        // Split at every "/" as written (not by Swift characters, where a "/" can join the one before it).
        let names = relative.unicodeScalars.split(separator: "/", omittingEmptySubsequences: true).map { String(String.UnicodeScalarView($0)) }
        for name in names {
            if name == ".." || name == "." { return .refused(refusedOutside) }
            if name.utf8.first == UInt8(ascii: ".") { return .refused(refusedHidden) }
        }
        let candidate = ([root] + names).joined(separator: "/")
        guard let real = realPath(candidate) else {
            // Missing, or a link to something missing: nothing is read either way.
            return names.isEmpty ? .refused(refusedUnreadable) : .notFound
        }
        guard isInside(real, root: root) else { return .refused(refusedOutside) }
        // Where the address really leads, not just its name: a link named config.js that leads to
        // .env, or into .git/, is refused too.
        if hasHiddenName(real, below: root) { return .refused(refusedHidden) }
        var info = stat()
        guard stat(real, &info) == 0 else { return .notFound }
        if info.st_mode & S_IFMT == S_IFDIR {
            guard wantsFolder else {
                let path = names.map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#;"))) ?? $0 }
                return .addSlash("/" + path.joined(separator: "/") + "/")
            }
            let index = real + "/index.html"
            guard let realIndex = realPath(index) else { return names.isEmpty ? .missingIndex : .notFound }
            guard isInside(realIndex, root: root) else { return .refused(refusedOutside) }
            if hasHiddenName(realIndex, below: root) { return .refused(refusedHidden) }
            return fileLookup(realIndex)
        }
        return fileLookup(real)
    }

    private static func fileLookup(_ real: String) -> Lookup {
        var info = stat()
        guard stat(real, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .notFound }
        // A Finder alias is a file that points somewhere else; Ariadne doesn't follow it.
        if (try? URL(fileURLWithPath: real).resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true { return .refused(refusedOutside) }
        return .file(real)
    }

    /// Opens a file `lookup` found, read-only, without following a symlink, and only if the opened
    /// file is still inside the folder, has no hidden name below the folder, and is still a plain
    /// file. These are checked on the file actually opened, before any of it is read, so a file or a
    /// folder swapped for a link after `lookup` is refused too. The caller closes the descriptor.
    static func openFile(_ real: String, root: String) -> Int32? {
        let fd = open(real, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              fcntl(fd, F_GETPATH, &buffer) != -1, !hasHiddenName(String(cString: buffer), below: root) else {
            close(fd); return nil
        }
        return fd
    }

    /// The type a browser expects for a file, by its extension.
    static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs", "cjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "map": return "application/json; charset=utf-8"
        case "txt", "md": return "text/plain; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "wasm": return "application/wasm"
        case "glb": return "model/gltf-binary"
        case "gltf": return "model/gltf+json"
        case "ktx2": return "image/ktx2"
        case "bin", "hdr", "exr", "drc": return "application/octet-stream"
        default:
            return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        }
    }

    /// The plain page shown for a folder with no index.html (never a blank panel).
    static func missingIndexPage(folderName: String) -> Data {
        page(title: "No index.html", heading: "“\(folderName)” has no index.html",
             text: "Ariadne shows a folder’s index.html. Add one to this folder, or open a different folder (··· › Open Folder…).")
    }
    static func notFoundPage(path: String) -> Data {
        page(title: "Not found", heading: "Not in this folder", text: "There’s nothing at \(path) in the folder Ariadne is showing.")
    }
    static func addSlashPage(_ path: String) -> Data {
        let target = escape(path)
        return Data("<!doctype html><html><head><meta charset=\"utf-8\"><meta http-equiv=\"refresh\" content=\"0; url=\(target)\"><title>\(target)</title></head><body><a href=\"\(target)\">\(target)</a></body></html>".utf8)
    }
    private static func page(title: String, heading: String, text: String) -> Data {
        Data("""
        <!doctype html><html><head><meta charset="utf-8"><meta name="color-scheme" content="light dark"><title>\(escape(title))</title>
        <style>body{font:15px -apple-system,sans-serif;margin:48px;max-width:560px;line-height:1.45}h1{font-size:21px;font-weight:600}</style>
        </head><body><h1>\(escape(heading))</h1><p>\(escape(text))</p></body></html>
        """.utf8)
    }
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// How a folder address reads in the address bar: the folder's name, the path inside it, and
    /// any query (`?v=2`), kept as written so the text opens the same address when typed again.
    static func display(_ url: URL, folderName: String) -> String {
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let encoded = parts?.percentEncodedPath ?? "/"
        let path = encoded.removingPercentEncoding ?? encoded
        return folderName + (path.isEmpty ? "/" : path) + (parts?.percentEncodedQuery.map { "?" + $0 } ?? "")
    }
}

// MARK: Access to the folder

/// The folder access macOS grants when Jason picks a folder: a security-scoped bookmark, held open
/// only while the folder is served. The app uses the real one; tests can count what it does.
struct AriadneFolderAccess {
    /// A bookmark for a folder Jason just picked.
    var bookmark: (URL) throws -> Data
    /// Opens a bookmark: the folder, whether the bookmark should be made again, and how to give the
    /// access back. Throws when the folder can't be reached any more.
    var open: (Data) throws -> (folder: URL, stale: Bool, release: () -> Void)

    static let system = AriadneFolderAccess(
        bookmark: { try $0.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) },
        open: { data in
            var stale = false
            let folder = try URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
            let started = folder.startAccessingSecurityScopedResource()
            return (folder, stale, { if started { folder.stopAccessingSecurityScopedResource() } })
        })
}

/// One opened folder: where it is, its address, and the access held while it's served. Closing it
/// (Close Folder, opening another folder, or going to a web page) gives the access back, and its
/// address stops answering.
@MainActor final class AriadneFolderSession {
    let folder: URL
    /// The folder's real path when it opened; every file served must be inside it.
    let root: String
    let name: String
    /// Random each time a folder opens, so an old folder's address never reaches a new one.
    let host: String
    private var release: (() -> Void)?
    private(set) var closed = false

    init?(folder: URL, release: @escaping () -> Void) {
        guard let root = AriadneFolder.realPath(folder.path) else { release(); return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isFolder), isFolder.boolValue else { release(); return nil }
        self.folder = folder
        self.root = root
        self.name = folder.lastPathComponent
        self.host = UUID().uuidString.lowercased()
        self.release = release
    }
    /// Revalidates a Folio grant before every local resource request. Never bookmarked by Ariadne.
    var projectLibrary: (() throws -> ReportLibrary)?
    /// Set when a file link in a room opened this folder (ProjectFileLink): whether the folder is still
    /// shared with that room's Project, asked again before every file. Such a page never starts an
    /// app, and says which files it was refused.
    var stillShared: (() -> Bool)?
    var isLinkedFile: Bool { stillShared != nil }
    var origin: String { "\(AriadneFolder.scheme)://\(host)" }
    var address: URL { URL(string: origin + "/")! }
    /// This folder's own address (and not another folder's).
    func owns(_ url: URL?) -> Bool { AriadneFolder.isFolderAddress(url) && url?.host?.lowercased() == host }

    func close() {
        guard !closed else { return }
        closed = true
        release?(); release = nil
    }
    deinit { release?() }
}
