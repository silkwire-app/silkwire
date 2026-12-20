import Foundation

/// Keeps the wrong copy of Silkwire Staging away from the live Staging library.
///
/// About 650 app copies on Jason's Mac share the identity app.silkwire.staging (build
/// folders, archives, installer backups). On Nov 13 macOS reopened a very old one against
/// the live library. Two rules, checked before the library is opened (Jason, Nov 13):
///
///  A. Only the installed copy (/Applications/Silkwire Staging.app) opens the live library.
///     Any other copy stops at one window, before a single library file is read or written.
///     Private test copies have their own identity and library and are not affected. A
///     deliberate work-folder run is possible only with an explicit switch AND a throwaway
///     library somewhere else (see `throwawayLibrary`).
///  B. The library remembers the newest build that has opened it (`Last Opened Build.json`).
///     An older build refuses it. "Older" means an earlier build time (`SilkwireBuiltAt`,
///     written by Scripts/build.swift), never Git hash order; a build without a recorded
///     time is treated as older than any recorded one (fail closed).
///     Roll Back is not a way around this (Codex, Nov 13): the installer's verified restore
///     puts back the library backup taken before the newer build first opened it, so the
///     record goes back with it and the older build finds a compatible library. Putting an
///     older app in place without restoring that library still stops at this guard.
enum LaunchGuard {
    static let recordName = LibraryBuildRecord.name
    /// Set to "1" (together with `throwawaySwitch`) to run a copy that is not installed.
    static let workFolderSwitch = "SILKWIRE_UNINSTALLED_RUN"
    /// Absolute path of a throwaway library for a work-folder run. Never the live library.
    static let throwawaySwitch = "SILKWIRE_THROWAWAY_LIBRARY"

    struct Build: Equatable {
        var builtAt: Date?
        var revision: String
        static var current: Build {
            let info = Bundle.main.infoDictionary ?? [:]
            return Build(builtAt: (info["SilkwireBuiltAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) },
                         revision: info["SilkwireGitRevision"] as? String ?? "")
        }
    }
    typealias Record = LibraryBuildRecord
    struct Refusal: Equatable {
        enum Kind: Equatable { case notInstalledCopy, newerLibrary(Record), unknownBuildTime(Record), cannotRecord(String) }
        var kind: Kind
        var installed: URL
        /// Offer "Open the installed copy" only when it exists and isn't this copy.
        var offersInstalledCopy: Bool
        var title: String {
            switch kind {
            case .notInstalledCopy: return "This is not the installed copy of \(AppEdition.displayName)"
            case .newerLibrary, .unknownBuildTime: return "This library was last used by a newer Silkwire"
            case .cannotRecord: return "Silkwire couldn't mark your library as opened by this build"
            }
        }
        /// One line for the store's notice when it refuses while opening the library.
        var message: String { title + ". " + detail(bundle: Bundle.main.bundleURL, own: .current) }
        func detail(bundle: URL, own: Build) -> String {
            switch kind {
            case .notInstalledCopy:
                return "This copy is at \(bundle.path). Only the copy in Applications opens your \(AppEdition.isBeta ? "" : "Staging ")library, so this one stopped before reading or changing anything."
            case .newerLibrary(let record), .unknownBuildTime(let record):
                let mine = own.builtAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "an unknown time"
                return "Your \(AppEdition.isBeta ? "" : "Staging ")library was last opened by a build from \(record.builtAt.formatted(date: .abbreviated, time: .shortened)). This build is from \(mine), so it could misread or overwrite newer data. Nothing was changed. " + (AppEdition.isBeta ? "Open the newer Silkwire instead." : "To go back to an older build on purpose, use Update › Roll Back, which also restores the matching library.")
            case .cannotRecord(let reason):
                return "\(AppEdition.displayName) records which build last opened your library, so an older build can't open it by mistake. Saving that record failed (\(reason)), so this build stopped before opening the library. Nothing else was changed. Check that the disk isn't full and that the library folder can be written, then open Silkwire again."
            }
        }
    }

    static func resolved(_ url: URL) -> String {
        WorkspaceEnvironment.destination(url)?.path ?? url.standardizedFileURL.path
    }
    static var installedCopy: URL { StagingInstaller.testInstallContext?.target ?? StagingInstaller.installApplications.appendingPathComponent(AppEdition.appFileName + ".app") }

    /// True only for the live Staging library. Private test copies, the verification build
    /// and the development build use other libraries and are never checked here.
    static func usesLiveLibrary(_ environment: WorkspaceEnvironment, live: URL = WorkspaceEnvironment.liveStagingLibrary) -> Bool {
        let guarded = StagingInstaller.testInstallContext?.library ?? live
        return environment.staging && !environment.agentTest && !environment.remoteTest
            && resolved(environment.library) == resolved(guarded)
    }

    /// The whole decision. Rule A is checked first and reads nothing from the library;
    /// rule B reads only the record file, through `readRecord`. Nothing is written here.
    static func check(environment: WorkspaceEnvironment, live: URL = WorkspaceEnvironment.liveStagingLibrary,
                      bundle: URL = Bundle.main.bundleURL, installed: URL = installedCopy, own: Build = .current,
                      readRecord: (URL) -> Record? = { readRecord(library: $0) }) -> Refusal? {
        guard usesLiveLibrary(environment, live: live) else { return nil }
        let isInstalled = resolved(bundle) == resolved(installed)
        let offers = !isInstalled && FileManager.default.fileExists(atPath: installed.path)
        guard isInstalled else { return Refusal(kind: .notInstalledCopy, installed: installed, offersInstalledCopy: offers) }
        guard let record = readRecord(environment.library) else { return nil }
        guard let mine = own.builtAt else { return Refusal(kind: .unknownBuildTime(record), installed: installed, offersInstalledCopy: offers) }
        return mine < record.builtAt ? Refusal(kind: .newerLibrary(record), installed: installed, offersInstalledCopy: offers) : nil
    }

    static func readRecord(library: URL) -> Record? {
        do { return try LibraryBuildRecord.read(in: library) }
        catch { return Record(builtAt: .distantFuture, revision: "unreadable record") }
    }

    /// True only when the error says the file does not exist.
    static func isMissingFile(_ error: Error) -> Bool {
        var next: NSError? = error as NSError
        while let current = next {
            if current.domain == NSCocoaErrorDomain, current.code == NSFileReadNoSuchFileError || current.code == NSFileNoSuchFileError { return true }
            if current.domain == NSPOSIXErrorDomain, current.code == Int(ENOENT) { return true }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// After the guard passed: remember this build if it is newer than the one recorded.
    /// The record only ever moves forward; a build without a build time never writes.
    /// True in a process whose build moved an existing library's record forward: the first launch
    /// of a newer build (an update) on a library an older build used. Work the older build was
    /// doing when it closed is not started again by this build (BackgroundJobDesk.restore).
    nonisolated(unsafe) static var movedRecordForward = false
    /// Kept in the library from the moment a newer build claims it until that build has settled the
    /// earlier build's job cards and saved them (ConversationStore). A launch that crashed in
    /// between leaves it, so the next launch still treats those jobs as cut off by the update.
    static let updateReviewMarker = ".update-review-pending"
    static func updateReviewPending(_ library: URL) -> Bool {
        movedRecordForward || FileManager.default.fileExists(atPath: library.appendingPathComponent(updateReviewMarker).path)
    }
    @discardableResult
    static func remember(_ own: Build, library: URL) throws -> Bool {
        guard let builtAt = own.builtAt else { return false }
        let previous = readRecord(library: library)
        if let current = previous, current.builtAt >= builtAt { return false }
        // A brand-new library has no folder yet; make it so the first record can be saved.
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let record = library.appendingPathComponent(recordName)
        let temp = library.appendingPathComponent(".build-record-" + UUID().uuidString)
        defer { if FileManager.default.fileExists(atPath: temp.path) { try? FileManager.default.removeItem(at: temp) } }
        #if SILKWIRE_UPDATER_TEST
        try UpdaterTestLaunch.willCommitRecord()
        #endif
        try encoder.encode(Record(builtAt: builtAt, revision: own.revision)).write(to: temp, options: .withoutOverwriting)
        try FolderMedia.fullSync(temp)
        try FolderMedia.fullSync(library)
        // An update (an older build's record is there): the review marker is saved for good BEFORE
        // the record moves forward. A crash between the two then still leaves the marker, so the
        // next launch treats the earlier build's work as cut off by the update and never starts or
        // sends it again (receipt 2, item 3). No marker, no record: this build refuses instead.
        if previous != nil {
            let marker = library.appendingPathComponent(updateReviewMarker)
            if !FileManager.default.fileExists(atPath: marker.path) {
                let markerTemp = library.appendingPathComponent(".update-review-" + UUID().uuidString)
                defer { if FileManager.default.fileExists(atPath: markerTemp.path) { try? FileManager.default.removeItem(at: markerTemp) } }
                try Data(own.revision.utf8).write(to: markerTemp, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: markerTemp.path)
                try FolderMedia.fullSync(markerTemp)
                guard rename(markerTemp.path, marker.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                try FolderMedia.fullSync(library)
            }
            #if SILKWIRE_UPDATER_TEST
            UpdaterTestLaunch.betweenMarkerAndRecord()
            #endif
        }
        guard rename(temp.path, record.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try FolderMedia.fullSync(library)
        if previous != nil { movedRecordForward = true }
        return true
    }

    /// The startup step after the guard passed: save the record, or stop. A newer build that
    /// opened the library without leaving its mark would let an older build in later, so a
    /// failed save is a refusal, never something to ignore (Codex, Nov 13).
    /// After saving it reads the record back: if what is there is newer than this build (it
    /// changed since the guard looked), that is a refusal too, never a silent continue.
    static func recordOrRefuse(_ own: Build, library: URL, installed: URL = installedCopy,
                               write: (Build, URL) throws -> Bool = { try remember($0, library: $1) },
                               readRecord: (URL) -> Record? = { readRecord(library: $0) }) -> Refusal? {
        do { _ = try write(own, library) }
        catch { return Refusal(kind: .cannotRecord(error.localizedDescription), installed: installed, offersInstalledCopy: false) }
        guard let record = readRecord(library) else { return nil }
        guard let mine = own.builtAt else { return Refusal(kind: .unknownBuildTime(record), installed: installed, offersInstalledCopy: false) }
        return mine < record.builtAt ? Refusal(kind: .newerLibrary(record), installed: installed, offersInstalledCopy: false) : nil
    }

    /// Called only after validating under both startup locks and before opening any writer.
    static func commitStartup(library: URL, own: Build = .current) -> Refusal? {
        #if SILKWIRE_TEST_HARNESS
        // The CLI test harness is not an app bundle and has no build timestamp.
        if own.builtAt == nil { return nil }
        #endif
        guard own.builtAt != nil else {
            return Refusal(kind: .cannotRecord("This app has no recorded build timestamp."), installed: installedCopy, offersInstalledCopy: false)
        }
        return recordOrRefuse(own, library: library)
    }

    /// The store's step. It runs while the store holds the installer's update lock (so a Roll
    /// Back cannot swap the library) and the library's own exclusive lock (so only one process
    /// is here at a time and record writes are serialized), immediately before the library is
    /// opened under those same locks: check, record, open, one protected sequence (Codex, Nov 13).
    static func admit(environment: WorkspaceEnvironment, live: URL = WorkspaceEnvironment.liveStagingLibrary,
                      bundle: URL = Bundle.main.bundleURL, installed: URL = installedCopy, own: Build = .current,
                      readRecord: (URL) -> Record? = { readRecord(library: $0) },
                      write: (Build, URL) throws -> Bool = { try remember($0, library: $1) }) -> Refusal? {
        guard usesLiveLibrary(environment, live: live) else { return nil }
        return check(environment: environment, live: live, bundle: bundle, installed: installed, own: own, readRecord: readRecord)
            ?? recordOrRefuse(own, library: environment.library, installed: installed, write: write, readRecord: readRecord)
    }

    /// A work-folder run's library: only with both switches, an absolute path, and never the
    /// live Staging library, anything inside it, or any other app's Application Support data.
    static func throwawayLibrary(_ variables: [String: String], live: URL = WorkspaceEnvironment.liveStagingLibrary,
                                 home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        guard variables[workFolderSwitch] == "1", let path = variables[throwawaySwitch], path.hasPrefix("/") else { return nil }
        guard let candidate = WorkspaceEnvironment.destination(URL(fileURLWithPath: path, isDirectory: true))?.path else { return nil }
        let support = resolved(home.appendingPathComponent("Library/Application Support", isDirectory: true))
        let liveRoot = resolved(live)
        guard candidate != liveRoot, !candidate.hasPrefix(liveRoot + "/"), !liveRoot.hasPrefix(candidate + "/"),
              candidate != support, !candidate.hasPrefix(support + "/") else { return nil }
        return URL(fileURLWithPath: candidate, isDirectory: true)
    }
}
