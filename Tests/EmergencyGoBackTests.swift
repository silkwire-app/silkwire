import Foundation

// Going back when the installed app is missing or damaged, not only when it is closed. Synthetic
// signed bundles and a synthetic SQLite library in a throwaway folder; no installer default path is
// ever used. Scripts/go-back.sh itself is rehearsed separately with real builds.
@main struct EmergencyGoBackTests {
    static let files = FileManager.default
    static func bundle(_ app: URL, revision: Character, identifier: String = "app.silkwire.staging") throws {
        try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try files.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Contents/MacOS/Silkwire").path)
        let info: [String: Any] = ["CFBundleExecutable": "Silkwire", "CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL", "SilkwireEnvironment": "staging", "SilkwireGitRevision": String(repeating: revision, count: 40)]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/codesign"); job.arguments = ["--force", "--sign", "-", "--timestamp=none", app.path]
        job.standardError = FileHandle.nullDevice; try job.run(); job.waitUntilExit()
        guard job.terminationStatus == 0 else { throw nativeFailure("Fixture signing failed") }
    }
    static func say(_ text: String, seq: Int, in library: URL) throws {
        let folder = library.appendingPathComponent("SQLite Library"); try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = try LibraryDatabase(url: folder.appendingPathComponent("Library.sqlite")), media = FolderMedia(directory: folder.appendingPathComponent("Media"))
        if seq == 0 { try database.saveConversation(["id": "room", "projectID": "project", "title": "Synthetic room", "draft": ""], position: 0, media: media) }
        try database.saveMessage(["id": "m\(seq)", "author": "Jason", "text": text, "state": "sent", "createdAt": 818_000_000.0 + Double(seq)], conversationID: "room", seq: seq, media: media)
    }
    struct Place { let installer: StagingInstaller; let backup: StagingInstaller.Backup; let old: StagingInstaller.Identity; let later: [String: String]; let snapshot: [String: String] }
    static func place() throws -> Place {
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("go-back-" + UUID().uuidString.prefix(8))
        let installer = StagingInstaller(applications: root.appendingPathComponent("Applications"), library: root.appendingPathComponent("Library"), processPaths: { [] })
        let oldApp = root.appendingPathComponent("old.app"), newApp = root.appendingPathComponent("new.app")
        try bundle(oldApp, revision: "a"); try bundle(newApp, revision: "b")
        let old = try StagingInstaller.identify(oldApp)
        try say("old", seq: 0, in: installer.library)
        _ = try installer.install(candidate: oldApp, reviewed: old)
        let receipt = try installer.install(candidate: newApp, reviewed: StagingInstaller.identify(newApp))
        try say("newer", seq: 1, in: installer.library)
        let backup = URL(fileURLWithPath: receipt["backup"] as! String)
        return try Place(installer: installer, backup: .init(path: backup, identity: old, savedAt: nil), old: old, later: StagingInstaller.manifest(installer.library),
                         snapshot: StagingInstaller.manifest(backup.deletingLastPathComponent().appendingPathComponent("Library")))
    }

    static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL " + label) } }
        func goBack(_ place: Place, _ installer: StagingInstaller? = nil) throws -> [String: Any] {
            let installer = installer ?? place.installer
            return try installer.recover(backup: place.backup, reviewed: place.old, libraryApproval: installer.reviewLibraryRecovery(backup: place.backup).fingerprint)
        }
        let damage: [(String, (URL) throws -> Void)] = [
            ("is missing", { try files.removeItem(at: $0) }),
            ("has lost its program", { try files.removeItem(at: $0.appendingPathComponent("Contents/MacOS/Silkwire")) }),
            ("has a program that can't run", { try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: $0.appendingPathComponent("Contents/MacOS/Silkwire").path) }),
            ("has a damaged program", { try Data("not a program".utf8).write(to: $0.appendingPathComponent("Contents/MacOS/Silkwire")) }),
            ("has lost its Info.plist", { try files.removeItem(at: $0.appendingPathComponent("Contents/Info.plist")) }),
            ("is an empty folder", { try files.removeItem(at: $0); try files.createDirectory(at: $0, withIntermediateDirectories: false) })
        ]
        for (what, breakIt) in damage {
            let place = try place(), target = place.installer.target
            try breakIt(target)
            let broken = files.fileExists(atPath: target.path) ? try StagingInstaller.manifest(target) : nil
            do {
                let receipt = try goBack(place)
                check(place.installer.installed()?.manifestSHA256 == place.old.manifestSHA256 && (try? StagingInstaller.manifest(place.installer.library)) == place.snapshot, "the installed app \(what): the older app and its library go back")
                check((try? StagingInstaller.manifest(URL(fileURLWithPath: receipt["laterLibraryRetained"] as? String ?? "/nonexistent"))) == place.later, "the installed app \(what): the newer library is kept whole")
                if let broken { check((try? StagingInstaller.manifest(URL(fileURLWithPath: receipt["retainedPrevious"] as? String ?? "/nonexistent"))) == broken, "the installed app \(what): what was left of it is kept aside, not deleted") }
                check(!place.installer.hasInterruptedOperation, "the installed app \(what): nothing is left unfinished")
            } catch { check(false, "the installed app \(what): \(error.localizedDescription)") }
        }

        // A damaged app is put back as it was when going back fails.
        do {
            let place = try place()
            try files.removeItem(at: place.installer.target.appendingPathComponent("Contents/Info.plist"))
            let broken = try StagingInstaller.manifest(place.installer.target)
            var failing = place.installer
            failing.beforeRecordSave = { if $0.libraryReplacementBegan, $0.receipt == nil { throw nativeFailure("Synthetic: the record could not be saved.") } }
            check((try? goBack(place, failing)) == nil && (try? StagingInstaller.manifest(place.installer.target)) == broken && (try? StagingInstaller.manifest(place.installer.library)) == place.later && !place.installer.hasInterruptedOperation,
                  "a failed go-back leaves even a damaged app, and the library, exactly where they were")
        }

        // What is not a damaged Staging app is still refused.
        do {
            let place = try place(), target = place.installer.target
            try files.removeItem(at: target); try bundle(target, revision: "c", identifier: "app.silkwire.native.ready.preview")
            let other = try StagingInstaller.manifest(target)
            check((try? goBack(place)) == nil && (try? StagingInstaller.manifest(target)) == other && (try? StagingInstaller.manifest(place.installer.library)) == place.later, "another app under that name is refused and untouched")
            let elsewhere = place.installer.applications.deletingLastPathComponent().appendingPathComponent("elsewhere.app")
            try files.moveItem(at: target, to: elsewhere); try files.createSymbolicLink(at: target, withDestinationURL: elsewhere)
            check((try? goBack(place)) == nil && (try? StagingInstaller.manifest(elsewhere)) == other && (try? StagingInstaller.manifest(place.installer.library)) == place.later, "so is a link")
        }

        // `repair` alone, for a go-back that was cut off.
        do {
            let place = try place()
            check(try place.installer.repair() == nil, "with nothing interrupted, repair does nothing")
            let current = try StagingInstaller.manifest(place.installer.target)
            var cut = place.installer, folder: URL?
            cut.beforeRecordSave = { record in
                guard record.libraryReplacementBegan, record.receipt == nil, let later = record.laterLibrary else { return }
                folder = URL(fileURLWithPath: later).deletingLastPathComponent()
                try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder!.path)
                throw nativeFailure("Synthetic: cut off.")
            }
            _ = try? goBack(place, cut)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder!.path)
            check(!files.fileExists(atPath: place.installer.library.path) && place.installer.hasInterruptedOperation, "a go-back was cut off with the library set aside")
            let busy = StagingInstaller(applications: place.installer.applications, library: place.installer.library, processPaths: { nil })
            check((try? busy.repair()) == nil && busy.hasInterruptedOperation, "repair waits while Staging may be open")
            let text = try place.installer.repair() ?? ""
            check(text.contains("put back") && (try? StagingInstaller.manifest(place.installer.target)) == current && (try? StagingInstaller.manifest(place.installer.library)) == place.later && !place.installer.hasInterruptedOperation, "repair puts both back: \(text)")
            _ = try goBack(place)
            check(place.installer.installed()?.manifestSHA256 == place.old.manifestSHA256 && (try? StagingInstaller.manifest(place.installer.library)) == place.snapshot, "and going back then works")
        }
        print("\(checks - failures)/\(checks) emergency go-back checks passed")
        if failures > 0 { exit(1) }
    }
}
