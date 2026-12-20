import Foundation

/// The app-side half of "an update proves itself" (StagingFirstLaunch has the shared half, which
/// the update helper also runs). Not compiled into the helper: it reads the open library.
extension StagingFirstLaunch {
    /// The new build has opened the library: it checks it is the same library (every room the old
    /// build listed) and that a save completes, then tells the helper. Only this makes it complete.
    static func verifyAfterUpdate(_ store: ConversationStore) async {
        guard let point = activePoint, let quitting else { return }
        let expected = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: point.appendingPathComponent(roomsName)))) ?? []
        let have = Set(store.conversations.map(\.id.uuidString))
        guard !expected.isEmpty, Set(expected).isSubset(of: have) else {
            let missing = expected.filter { !have.contains($0) }.count
            reportUnusableLibrary(expected.isEmpty ? "The old Silkwire didn't say which library it had open, so this one can't confirm it opened the same library." : "This Silkwire opened a library that is missing \(missing) of the \(expected.count) rooms the old Silkwire had. It may be the wrong library.", claimed: LaunchGuard.movedRecordForward)
            return
        }
        guard await store.saveDurably(), store.storageError == nil else {
            reportUnusableLibrary("This Silkwire opened your library but couldn't finish a save to it.", claimed: true)
            return
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let verified = Verified(process: quitting.1, version: version, rooms: have.count, checkedAt: Date())
        try? encoder.encode(verified).write(to: point.appendingPathComponent(verifiedName), options: .withoutOverwriting)
        log("Updated Silkwire checked the library: \(expected.count) rooms found, save completed.")
    }

    /// The old build, put back after a paused update: once it has opened and checked the library
    /// (its files, every room it had before the update by ID, and a save), and only then, it says
    /// the library is safe. Otherwise it says what it found and checks again next time.
    static func checkAfterPausedUpdate(_ store: ConversationStore) async {
        let installer = StagingInstaller.testInstallContext ?? StagingInstaller()
        let marker = installer.backups.appendingPathComponent(pausedMarkerName)
        guard let data = try? Data(contentsOf: marker) else { return }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let paused = try? decoder.decode(Paused.self, from: data)
        // A save can succeed without touching a locked file, so the files are checked first, the
        // same way the new build checked them; "safe" only when both pass (test 10c).
        if let problem = StagingFirstLaunch.fileProblem(store.directory) {
            store.status = pausedLead + " " + problem + " Silkwire will check again when it next opens."
            return
        }
        // Every room this Silkwire had before the update, by ID, the way the new build checks them.
        let kept = paused?.point.map { " A copy of your library from before the update is kept at “\($0)/Library”." } ?? ""
        guard let expected = paused?.rooms, !expected.isEmpty else {
            store.status = pausedLead + " This Silkwire can't confirm every room it had before the update is here, because the list of those rooms is missing, so it won't call your library safe." + kept
            return
        }
        let have = Set(store.conversations.map(\.id.uuidString))
        let missing = expected.filter { !have.contains($0) }
        guard missing.isEmpty else {
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? encoder.encode(["checkedAt": ISO8601DateFormatter().string(from: Date()), "missingRooms": missing.joined(separator: ","), "expectedRooms": String(expected.count)])
                .write(to: installer.backups.appendingPathComponent("Library Missing Rooms After Pause.json"), options: .atomic)
            store.status = pausedLead + " \(missing.count) of the \(expected.count) rooms this Silkwire had before the update " + (missing.count == 1 ? "isn't" : "aren't") + " in your library now, so it won't call your library safe." + kept
            return
        }
        guard store.storageError == nil, await store.saveDurably(), store.storageError == nil else {
            store.status = pausedLead + " This Silkwire couldn't finish checking it yet."
            return
        }
        try? FileManager.default.removeItem(at: marker)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(["checkedAt": ISO8601DateFormatter().string(from: Date()), "rooms": String(store.conversations.count), "expectedRoomsFound": String(expected.count)])
            .write(to: installer.backups.appendingPathComponent("Library Checked After Pause.json"), options: .atomic)
        store.status = "Your library is safe. This Silkwire opened it and checked it. The update" + (paused.map { " to \($0.version)" } ?? "") + " didn't finish, so you're still on this version."
    }
}
