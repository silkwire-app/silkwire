import Foundation

/// The local seat's library preference, separate from its stable provider key (`eve`).
/// Like the remote catalog, this snapshot belongs to the app's currently opened library.
/// Startup activates it only after a library has been successfully decoded under its lock.
enum LocalOpenClawSeat {
    private static let lock = NSLock()
    // A runtime opened without a library uses the historical identity conservatively.
    private static var currentName = "Eve"
    private static var previousAuthors: Set<String> = []

    static var displayName: String {
        lock.lock(); defer { lock.unlock() }
        return currentName
    }
    static var authorAliases: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return previousAuthors.union(["Eve", "OpenClaw", currentName])
    }
    static func activate(_ preferences: WorkspacePreferences) {
        lock.lock(); defer { lock.unlock() }
        currentName = preferences.localOpenClawDisplayName
        previousAuthors = Set(preferences.localOpenClawAuthorAliases)
    }
}
