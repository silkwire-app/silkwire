import AppKit
import SwiftUI

/// A teammate's own avatar picture, chosen with "Change avatar…" on that teammate's Teammates page
/// (Polish 4). Each teammate has its own file, `Teammate Avatars/<seat ID>.png` in this app's
/// library, so changing Hedy's never changes Eve's even though both show the OpenClaw mark.
///
/// It stays on this Mac. Silkwire only draws it: it is never attached, quoted, written into a
/// briefing or sent to any teammate (PolishFourTests captures every outgoing field to prove it).
/// "Reset" removes that one plain file and the teammate goes back to its company mark (or its letter).
@MainActor final class TeammateAvatarPictures: ObservableObject {
    static let shared = TeammateAvatarPictures()
    /// Tests point this at a folder inside their synthetic root.
    static var folderOverride: URL?
    static var folder: URL {
        folderOverride ?? WorkspaceEnvironment.current.library.appendingPathComponent("Teammate Avatars", isDirectory: true)
    }
    /// Only a plain seat ID names a file ("claude", "eve", "remote-<uuid>"). Anything else (a path,
    /// dots, capitals, an empty name) has no file and can't be given one.
    static func url(_ agent: String) -> URL? {
        guard !agent.isEmpty, agent.count <= 64,
              agent.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_" }) else { return nil }
        return folder.appendingPathComponent(agent + ".png")
    }

    /// Read once per file and kept. Not published: reading in a view body never sends a change;
    /// only Change and Reset do.
    private var cache: [String: NSImage?] = [:]

    /// The teammate's own picture, or nil when they have none.
    func picture(_ agent: String) -> NSImage? {
        guard let url = Self.url(agent) else { return nil }
        if let known = cache[url.path] { return known }
        let loaded = (try? Data(contentsOf: url)).flatMap { NSImage(data: $0) }
        cache[url.path] = .some(loaded)
        return loaded
    }

    /// Saves a square, centred 256-point PNG of the chosen picture as this teammate's avatar only.
    func change(_ agent: String, from source: URL) throws {
        guard let url = Self.url(agent) else { throw nativeFailure("This teammate can't have a picture of its own.") }
        let accessed = source.startAccessingSecurityScopedResource(); defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        guard let image = NSImage(contentsOf: source), let png = UserPhoto.squared(image) else {
            throw nativeFailure("That file isn't a picture Silkwire can read. Choose a PNG, JPEG or HEIC picture.")
        }
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try png.write(to: url, options: .atomic)
        objectWillChange.send()
        cache[url.path] = .some(NSImage(data: png))
    }

    /// Removes this teammate's picture (no one else's), so the default avatar comes back. Nothing to
    /// remove is not an error. When Reset can't be sure the entry is a plain file Silkwire saved, it
    /// throws and changes nothing (see `removeStoredPicture`).
    func reset(_ agent: String) throws {
        guard let url = Self.url(agent) else { return }
        try Self.removeStoredPicture(at: url)
        objectWillChange.send()
        cache[url.path] = .some(nil)
    }

    static let resetRefusedFolder = "Silkwire couldn't reset this avatar because its folder has been moved or linked elsewhere. Nothing was removed."
    static let resetRefusedEntry = "Silkwire couldn't safely remove the saved avatar. Nothing was removed."
    static let resetFailed = "Couldn't reset the avatar. Try again."

    /// Removes one name, `<folder>/<seat ID>.png`, and only when it is a plain file:
    /// - The folder is opened without following a link (O_NOFOLLOW). If "Teammate Avatars" is a link
    ///   (the folder was redirected) or not a folder, nothing is touched.
    /// - The entry is looked at relative to that open folder, without following a link. A folder, a
    ///   link or anything else that isn't a plain file is left as it is.
    /// - `unlinkat` without AT_REMOVEDIR removes that one name. It can't remove a folder and never
    ///   recurses; had the entry been swapped for a link after the check, it removes the link, never
    ///   its target. The original photo was only read when the avatar was chosen, and another
    ///   teammate's file has another name, so neither can be reached from here.
    private static func removeStoredPicture(at url: URL) throws {
        let name = url.lastPathComponent
        let folder = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else {
            if errno == ENOENT { return } // no folder yet, so no picture
            throw nativeFailure(errno == ELOOP || errno == ENOTDIR ? resetRefusedFolder : resetFailed)
        }
        defer { close(folder) }
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return } // nothing to remove
            throw nativeFailure(resetFailed)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw nativeFailure(resetRefusedEntry) }
        guard unlinkat(folder, name, 0) == 0 || errno == ENOENT else { throw nativeFailure(resetFailed) }
    }

    /// Forgets what was read, so the next draw reads the files again (tests switch folders).
    func forgetCache() { objectWillChange.send(); cache = [:] }

    /// Lets the person pick a picture for one teammate. Nil if they cancelled.
    static func choose(for name: String) -> URL? {
        let panel = NSOpenPanel(); panel.title = "Choose an avatar for \(name)"; panel.prompt = "Use this picture"
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.message = "It stays on this Mac and only changes \(name)'s avatar. It's never sent to \(name) or anyone else."
        return panel.runModal() == .OK ? panel.url : nil
    }
}
