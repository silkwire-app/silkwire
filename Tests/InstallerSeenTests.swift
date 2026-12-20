import Foundation

// Installer fix 1, for callers that have no library review to carry: `repair`, and going back to a
// backup that has no library. They pass what they found installed before they waited for their turn.
@main struct InstallerSeenTests {
    static let files = FileManager.default
    static func bundle(_ app: URL, revision: Character) throws {
        try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try files.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Contents/MacOS/Silkwire").path)
        let info: [String: Any] = ["CFBundleExecutable": "Silkwire", "CFBundleIdentifier": "app.silkwire.staging", "CFBundlePackageType": "APPL", "SilkwireEnvironment": "staging", "SilkwireGitRevision": String(repeating: revision, count: 40)]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/codesign"); job.arguments = ["--force", "--sign", "-", "--timestamp=none", app.path]
        job.standardError = FileHandle.nullDevice; try job.run(); job.waitUntilExit()
        guard job.terminationStatus == 0 else { throw nativeFailure("Fixture signing failed") }
    }
    static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL " + label) } }
        func place() throws -> (StagingInstaller, StagingInstaller.Backup) {
            let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("seen-" + UUID().uuidString.prefix(8))
            let installer = StagingInstaller(applications: root.appendingPathComponent("Applications"), library: root.appendingPathComponent("Library"), processPaths: { [] })
            let old = root.appendingPathComponent("old.app"), new = root.appendingPathComponent("new.app")
            try bundle(old, revision: "a"); try bundle(new, revision: "b")
            let identity = try StagingInstaller.identify(old)
            _ = try installer.install(candidate: old, reviewed: identity)
            let receipt = try installer.install(candidate: new, reviewed: StagingInstaller.identify(new))
            return (installer, .init(path: URL(fileURLWithPath: receipt["backup"] as! String), identity: identity, savedAt: nil))
        }
        func cutOff(_ installer: StagingInstaller) throws -> StagingInstaller.InterruptedOperation {
            let folder = installer.backups.appendingPathComponent("cut-off"); try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let aside = folder.appendingPathComponent("Silkwire Staging.app"); try files.moveItem(at: installer.target, to: aside)
            let record = StagingInstaller.InterruptedOperation(action: "install", hadPrevious: true, retainedPrevious: aside.path)
            try JSONEncoder().encode(record).write(to: installer.interruptedMarker); return record
        }
        do {
            let (installer, _) = try place(); var record = try cutOff(installer)
            let seen = try installer.installedState(); record.attempt = UUID()
            try JSONEncoder().encode(record).write(to: installer.interruptedMarker)
            let before = try StagingInstaller.manifest(installer.applications)
            check((try? installer.repair(seen: seen)) == nil && (try? StagingInstaller.manifest(installer.applications)) == before, "repair refuses a record that changed while it waited, and touches nothing")
            check(try installer.repair(seen: installer.installedState())?.contains("put back") == true && installer.installed()?.revision.first == "b" && !installer.hasInterruptedOperation, "asked again about the record that is there, it repairs")
        }
        do {
            let (installer, _) = try place(); _ = try cutOff(installer)
            let seen = try installer.installedState(); try bundle(installer.target, revision: "c")
            let before = try StagingInstaller.manifest(installer.applications)
            check((try? installer.repair(seen: seen)) == nil && (try? StagingInstaller.manifest(installer.applications)) == before, "repair refuses an app that appeared while it waited, and touches nothing")
        }
        do {
            let (installer, backup) = try place(), seen = try installer.installedState()
            try files.removeItem(at: installer.target); try bundle(installer.target, revision: "c")
            let before = try StagingInstaller.manifest(installer.applications)
            check((try? installer.recover(backup: backup, reviewed: backup.identity!, seen: seen)) == nil && (try? StagingInstaller.manifest(installer.applications)) == before, "with no library to review, going back still refuses another build")
            _ = try installer.recover(backup: backup, reviewed: backup.identity!, seen: installer.installedState())
            check(installer.installed()?.revision.first == "a", "and goes back over the build that was seen")
        }
        do {
            let (installer, _) = try place(), program = installer.target.appendingPathComponent("Contents/MacOS/Silkwire")
            try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: program.path)
            let seen = try installer.installedState()
            let again = try installer.installedState(); check(again == seen, "an app that can't be read is still the same app a moment later")
            try files.removeItem(at: program); try Data("x".utf8).write(to: program); try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: program.path)
            let other = try installer.installedState(); check(other != seen, "and another one that can't be read is not")
        }
        print("\(checks - failures)/\(checks) installer seen checks passed")
        if failures > 0 { exit(1) }
    }
}
