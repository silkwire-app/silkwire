import Foundation

/// A link to a file in a room message (Jason, Dec 17). It opens in Ariadne, and only when the file
/// exists inside one of this Project's shared folders once every symbolic link is resolved. The page
/// then gets its own files by the folder preview's rules (`AriadneFolder.lookup` and `openFile`),
/// rooted at that shared folder, so nothing it loads can come from anywhere else on this Mac.
///
/// Nothing here opens, runs or hands a file to another app: a script is shown as its text.
enum ProjectFileLink {
    /// Where an allowed file is: the shared folder that holds it, and its address in that folder.
    struct Page {
        let grant: ProjectFolder
        /// The shared folder, and its real path (every symbolic link resolved).
        let folder: URL
        let root: String
        /// The file's address in the folder, percent-encoded, with the link's own query and fragment.
        let address: String
        let name: String
    }
    struct Refusal: Error, Equatable { let reason: String }

    static let noLongerShared = "This folder is no longer shared with the Project."
    static let protectedFile = "Files that may hold passwords or keys aren't opened."

    /// `file:///…`, or a plain absolute path. Anything else in a message stays plain text.
    static func isFileLink(_ url: URL) -> Bool {
        if url.scheme?.lowercased() == "file" { return true }
        return url.scheme == nil && url.host == nil && url.path.hasPrefix("/")
    }

    @MainActor static func resolve(_ url: URL, in project: Project?, environment: WorkspaceEnvironment) -> Result<Page, Refusal> {
        func no(_ reason: String) -> Result<Page, Refusal> { .failure(Refusal(reason: reason)) }
        guard isFileLink(url), ["", "localhost"].contains(url.host?.lowercased() ?? ""),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let path = parts.percentEncodedPath.removingPercentEncoding, path.hasPrefix("/"), !path.contains("\0") else { return no("That isn't a readable file address.") }
        guard let project else { return no("This room has no Project, so no folders are shared with it.") }
        guard let real = AriadneFolder.realPath(path) else { return no("There's no file there any more.") }
        // The widest shared folder that holds it: everything inside is shared, so the page's own files
        // are reachable wherever they sit in it.
        var best: (grant: ProjectFolder, folder: URL, root: String)?, unreachable = false
        for grant in FolioModel.folders(in: project, environment: environment) {
            guard let root = AriadneFolder.realPath(grant.path), AriadneFolder.isInside(real, root: root) else { continue }
            // Shared, but its saved permission no longer leads there, or it's a protected place.
            guard let folder = try? nativeResolveProjectFolder(grant), environment.permitsFolioRoot(folder), AriadneFolder.realPath(folder.path) == root else { unreachable = true; continue }
            if best.map({ root.utf8.count < $0.root.utf8.count }) ?? true { best = (grant, folder, root) }
        }
        guard let best else { return no(unreachable ? "Its shared folder can't be opened. Choose the folder again in Project settings." : "It's outside the folders shared with “\(project.name)”.") }
        var info = stat()
        guard stat(real, &info) == 0 else { return no("There's no file there any more.") }
        if info.st_mode & S_IFMT == S_IFDIR { return no("That's a folder, not a file.") }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#;"))
        var address = ""
        for name in real.utf8.dropFirst(best.root.utf8.count).split(separator: UInt8(ascii: "/")) {
            guard let encoded = String(decoding: name, as: UTF8.self).addingPercentEncoding(withAllowedCharacters: allowed) else { return no("That isn't a readable file address.") }
            address += "/" + encoded
        }
        switch AriadneFolder.lookup(percentEncodedPath: address, root: best.root) {
        case .file(let found) where found == real: break
        case .refused(let why): return no(why)
        default: return no("There's no file there any more.")
        }
        if isProtected(real, below: best.root) { return no(protectedFile) }
        guard let fd = AriadneFolder.openFile(real, root: best.root) else { return no("It can't be read.") }
        defer { close(fd) }
        guard isShowable(documentType(real, fd: fd)) else { return no("Ariadne can't show this kind of file.") }
        address += parts.percentEncodedQuery.map { "?" + $0 } ?? ""
        address += parts.percentEncodedFragment.map { "#" + $0 } ?? ""
        return .success(Page(grant: best.grant, folder: best.folder, root: best.root, address: address, name: (real as NSString).lastPathComponent))
    }

    /// Keys, databases and files named for passwords, as the teammates' own file access refuses them
    /// (NativeScopedRoot.excluded). What a page is made of is always served: design-tokens.css isn't
    /// a secret, and neither is a script in node_modules or dist.
    static func isProtected(_ real: String, below root: String) -> Bool {
        let names = real.utf8.dropFirst(root.utf8.count).split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
        guard let file = names.last, !pageParts.contains((file as NSString).pathExtension.lowercased()) else { return false }
        return names.contains { NativeScopedRoot.excluded($0) && !NativeScopedRoot.excludedDirectories.contains($0.lowercased()) }
    }
    private static let pageParts: Set<String> = ["html", "htm", "css", "js", "mjs", "cjs", "map", "svg", "png", "jpg", "jpeg", "gif", "webp", "avif", "ico", "woff", "woff2", "ttf", "otf",
                                                "mp3", "mp4", "m4a", "m4v", "mov", "wav", "ogg", "webm", "wasm", "glb", "gltf", "ktx2"]

    /// The type a file opened as the page itself is served with. Source code, logs and scripts have no
    /// type a browser shows; when they're text, they're shown as text.
    static func documentType(_ real: String, fd: Int32) -> String {
        let type = AriadneFolder.mimeType(forExtension: (real as NSString).pathExtension)
        // ".ts" is TypeScript far more often than it is a video stream.
        if isShowable(type), !type.hasPrefix("video/mp2t") { return type }
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = pread(fd, &bytes, bytes.count, 0)
        return count >= 0 && looksLikeText(Data(bytes.prefix(count))) ? "text/plain; charset=utf-8" : type
    }
    static func looksLikeText(_ start: Data) -> Bool {
        guard !start.contains(0) else { return false }
        // The last character may be cut in half.
        return (0...3).contains { start.count >= $0 && String(data: start.dropLast($0), encoding: .utf8) != nil }
    }
    static func isShowable(_ type: String) -> Bool {
        let type = type.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if ["text/", "video/", "audio/"].contains(where: type.hasPrefix) { return true }
        if type.hasPrefix("image/") { return !type.contains("photoshop") && type != "image/ktx2" }
        return ["application/json", "application/pdf", "application/xml", "application/xhtml+xml"].contains(type)
    }
}

/// Files a page asked for and didn't get, gathered into one notice.
struct AriadneBlockedFiles {
    private(set) var entries: [(name: String, why: String)] = []
    static let limit = 50
    mutating func add(_ name: String, _ why: String) -> Bool {
        guard entries.count < Self.limit, !entries.contains(where: { $0.name == name }) else { return false }
        entries.append((name, why)); return true
    }
    var text: String {
        let named = entries.prefix(3).map { "“\($0.name.prefix(80))”" }.joined(separator: ", ") + (entries.count > 3 ? " and \(entries.count - 3) more" : "")
        var reasons: [String] = []
        for entry in entries where !reasons.contains(entry.why) { reasons.append(entry.why) }
        return (entries.count == 1 ? "Ariadne didn't load a file this page asked for: " : "Ariadne didn't load \(entries.count) files this page asked for: ") + named + ". " + reasons.prefix(2).joined(separator: " ") + " The rest of the page is shown."
    }
    static let outside = "That's outside the shared folder."
    /// Finds what the page asks for that WebKit stops, or squeezes back into the folder, before
    /// Ariadne's handler ever sees the address: `file:` addresses, and "../" past the folder's top.
    /// It only reports; it decides nothing. Runs in a content world of its own.
    static let messageName = "ariadneBlockedFile"
    /// In front of an address that was clicked: that always gets an answer, even when the page was
    /// already refused the same file.
    static let linkPrefix = "link "
    static func linkText(_ name: String, _ why: String) -> String { "Ariadne can't open “\(name.prefix(80))”. \(why)" }
    static let script = """
        (() => {
          const post = (raw) => { try { window.webkit.messageHandlers.\(messageName).postMessage(String(raw).slice(0, 300)); } catch (error) {} };
          const leaves = (raw) => {
            raw = String(raw || "").trim();
            if (/^file:/i.test(raw)) return true;
            if (/^([a-z][a-z0-9+.-]*:|\\/\\/|#)/i.test(raw) || !raw) return false;
            const path = raw.split(/[?#]/)[0].replace(/%2e/gi, ".");
            let depth = 0;
            try { depth = path.startsWith("/") ? 0 : new URL(document.baseURI).pathname.split("/").length - 2; } catch (error) { return false; }
            for (const name of path.split("/")) {
              if (name === "" || name === ".") continue;
              if (name === "..") { depth -= 1; if (depth < 0) return true; } else { depth += 1; }
            }
            return false;
          };
          const check = (element) => {
            if (!element || !element.getAttribute) return;
            const names = element.tagName.toLowerCase() === "link" || element.tagName.toLowerCase() === "image" ? ["href", "xlink:href"] : ["src", "data", "poster"];
            for (const name of names) { const raw = element.getAttribute(name); if (leaves(raw)) post(raw); }
            for (const part of (element.getAttribute("srcset") || "").split(",")) { const raw = part.trim().split(/\\s+/)[0]; if (leaves(raw)) post(raw); }
          };
          const scan = () => {
            document.querySelectorAll("[src], [srcset], [poster], object[data], link[href], image").forEach(check);
            for (const sheet of document.styleSheets) {
              try {
                for (const rule of sheet.cssRules) for (const found of rule.cssText.matchAll(/url\\(\\s*["']?(file:[^"')]+)/gi)) post(found[1]);
              } catch (error) {}
            }
          };
          addEventListener("error", (event) => { if (event.target !== window) check(event.target); }, true);
          addEventListener("DOMContentLoaded", scan); addEventListener("load", scan);
          addEventListener("click", (event) => {
            const link = event.target && event.target.closest ? event.target.closest("a[href], area[href]") : null;
            if (link && leaves(link.getAttribute("href"))) post("\(linkPrefix)" + link.getAttribute("href"));
          }, true);
        })();
        """
}
