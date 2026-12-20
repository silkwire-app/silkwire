import CryptoKit
import Foundation

// Update window 1 (Jason, Dec 3): which build, if any, the Update window offers.
//
// One place only: the current promotion in the loading dock, i.e. `<dock>/WHATS-HERE.txt` and
// `<dock>/Silkwire Staging.app` beside it. Handoffs, superseded-* and previous/ folders and team
// workspaces are never looked at. A build is offered only when ALL of these hold:
//   - the record approves it ("OK TO UPDATE: yes …"; anything else is a hold),
//   - it is for the running app's channel (bundle identifier),
//   - the bundle's tree checksum equals the one promotion wrote in the record (never one the updater
//     works out and then trusts), and its revision and build time agree with the record,
//   - it was built after the running app (older apps are never updates).
// A record that can't verify its bundle gives "Couldn't verify this update" and no install.

/// The exact-bundle checksum promotion records as "bundle tree SHA-256" (found in the live
/// WHATS-HERE.txt; the convention of handoffs/combine/preview-1/fix-2 and staging-install).
/// It is the SHA-256 of a manifest with one line per entry under the .app folder (the folder itself
/// is not listed):
///     dir  <TAB> <mode> <TAB> -      <TAB> <relative path> <LF>
///     file <TAB> <mode> <TAB> <sha256 of the bytes, lowercase hex> <TAB> <relative path> <LF>
/// `mode` is the permission bits as 4 octal digits (st_mode & 07777, e.g. 0755), lines sorted by
/// path bytes (UTF-8), every line ending in LF. Links and any other entry type make the bundle
/// unverifiable: the recorded convention has no line for them, so we refuse rather than guess.
enum BundleTreeHash {
    struct Unverifiable: Error, Equatable { let reason: String }

    static func manifest(_ app: URL) throws -> String {
        var top = stat()
        guard lstat(app.path, &top) == 0 else { throw Unverifiable(reason: "The app bundle isn't there.") }
        guard (top.st_mode & S_IFMT) == S_IFDIR else { throw Unverifiable(reason: "The app is a link or a file, not a bundle folder.") }
        var lines: [(path: String, line: String)] = []
        func walk(_ folder: URL, _ prefix: String) throws {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path) }
            catch { throw Unverifiable(reason: "Couldn't read \(prefix.isEmpty ? "the bundle" : prefix).") }
            for name in names {
                let url = folder.appendingPathComponent(name), path = prefix.isEmpty ? name : prefix + "/" + name
                var info = stat()
                guard lstat(url.path, &info) == 0 else { throw Unverifiable(reason: "Couldn't inspect \(path).") }
                let mode = String(format: "%04o", Int(info.st_mode & 0o7777))
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    lines.append((path, "dir\t\(mode)\t-\t\(path)\n"))
                    try walk(url, path)
                case S_IFREG:
                    lines.append((path, "file\t\(mode)\t\(try fileSHA256(url, path))\t\(path)\n"))
                default:
                    throw Unverifiable(reason: "\(path) is a link or special file, which the bundle checksum can't cover.")
                }
            }
        }
        try walk(app, "")
        return lines.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }.map(\.line).joined()
    }
    static func sha256(_ app: URL) throws -> String { hex(SHA256.hash(data: Data(try manifest(app).utf8))) }
    static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 { digest.map { String(format: "%02x", $0) }.joined() }
    private static func fileSHA256(_ url: URL, _ path: String) throws -> String {
        guard let file = try? FileHandle(forReadingFrom: url) else { throw Unverifiable(reason: "Couldn't read \(path).") }
        defer { try? file.close() }
        var digest = SHA256()
        while true {
            let count = try autoreleasepool { () throws -> Int in
                guard let chunk = try file.read(upToCount: 1 << 20), !chunk.isEmpty else { return 0 }
                digest.update(data: chunk); return chunk.count
            }
            if count == 0 { break }
        }
        return hex(digest.finalize())
    }
}

/// What promotion wrote in `<dock>/WHATS-HERE.txt`, read as plain facts. Nothing here is trusted
/// until the bundle beside it matches `bundleTreeSHA256`.
struct PromotionRecord: Equatable {
    var sha256: String
    /// "OK TO UPDATE: yes …" and no "NOT OK…" line.
    var approved: Bool
    /// The line that decided approval, word for word (shown under Advanced).
    var approvalLine: String?
    var bundleTreeSHA256: String?
    /// More than one different "bundle tree SHA-256" in one record: it can't name one bundle.
    var checksumConflict: Bool
    /// "codesign Identifier=<bundle id>".
    var channel: String?
    /// "SilkwireGitRevision <40 hex>".
    var revision: String?
    /// "built <ISO 8601>".
    var builtAt: Date?
    /// "Build: <short> …", for Advanced only.
    var buildLine: String?
    /// "Release notes SHA-256: <64 hex>" (optional): the SHA-256 of RELEASE-NOTES.md's bytes.
    var releaseNotesSHA256: String?
    /// More than one different notes checksum: the notes can't be matched.
    var notesChecksumConflict = false

    static func parse(_ data: Data) -> PromotionRecord {
        let text = String(decoding: data, as: UTF8.self)
        func all(_ pattern: String, _ options: NSRegularExpression.Options = []) -> [String] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
            return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                Range(match.range(at: match.numberOfRanges > 1 ? 1 : 0), in: text).map { String(text[$0]) }
            }
        }
        let lines = text.components(separatedBy: .newlines)
        let held = lines.first { $0.range(of: #"^\s*NOT\s+OK(AY)?\b.*\bTO\s+UPDATE\b"#, options: [.regularExpression, .caseInsensitive]) != nil }
        let yes = lines.first { $0.range(of: #"^\s*OK(AY)?\s+TO\s+UPDATE\s*:\s*yes\b"#, options: [.regularExpression, .caseInsensitive]) != nil }
        let anyApproval = lines.first { $0.range(of: #"^\s*OK(AY)?\s+TO\s+UPDATE\b"#, options: [.regularExpression, .caseInsensitive]) != nil }
        let sums = Set(all(#"bundle tree SHA-256[:\s]+([0-9a-fA-F]{64})\b"#, [.caseInsensitive]).map { $0.lowercased() })
        let revisions = Set(all(#"SilkwireGitRevision[:\s]+([0-9a-f]{40})\b"#))
        let channels = Set(all(#"Identifier=([A-Za-z0-9.\-]+)"#))
        let built = Set(all(#"\bbuilt\s+(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)"#))
        let noteSums = Set(all(#"Release notes SHA-256:\s*([0-9a-fA-F]{64})\b"#, [.caseInsensitive]).map { $0.lowercased() })
        return PromotionRecord(
            sha256: BundleTreeHash.hex(SHA256.hash(data: data)),
            approved: held == nil && yes != nil,
            approvalLine: (held ?? yes ?? anyApproval)?.trimmingCharacters(in: .whitespaces),
            bundleTreeSHA256: sums.count == 1 ? sums.first : nil,
            checksumConflict: sums.count > 1,
            channel: channels.count == 1 ? channels.first : nil,
            revision: revisions.count == 1 ? revisions.first : nil,
            builtAt: built.count == 1 ? built.first.flatMap { ISO8601DateFormatter().date(from: $0) } : nil,
            buildLine: lines.first { $0.hasPrefix("Build:") }?.trimmingCharacters(in: .whitespaces),
            releaseNotesSHA256: noteSums.count == 1 ? noteSums.first : nil,
            notesChecksumConflict: noteSums.count > 1)
    }
}

/// Jason's highlights: `RELEASE-NOTES.md` beside WHATS-HERE.txt, one Markdown bullet per
/// highlight, in his order. They show only when the file's SHA-256 equals "Release notes SHA-256:"
/// in the record. No field, no file, a mismatch, or no bullets means no highlights, never a blocked
/// build. Nothing else (review text, receipts, summaries) ever stands in for them.
enum ReleaseNotes {
    static let fileName = "RELEASE-NOTES.md"
    static let shown = 5
    static func bullets(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let marker = trimmed.first, "-*+".contains(marker), trimmed.dropFirst().first == " " else { return nil }
            let item = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            return item.isEmpty ? nil : item
        }
    }
    /// Whether the highlights can be shown. Only `.matched` shows them; nothing else blocks the build.
    enum Status: Equatable, Sendable {
        /// RELEASE-NOTES.md's bytes match "Release notes SHA-256:" in the record.
        case matched
        /// The record names no notes checksum, so the notes can't be tied to this promotion.
        case noChecksum
        /// The record names a checksum but there is no RELEASE-NOTES.md.
        case missing
        /// The file's bytes don't match the recorded checksum (or the record names two).
        case mismatched
        var reason: String? {
            switch self {
            case .matched: return nil
            case .noChecksum: return "Highlights hidden: the record has no release notes checksum."
            case .missing: return "Highlights hidden: the record names release notes, but there's no \(fileName)."
            case .mismatched: return "Highlights hidden: \(fileName) doesn't match its recorded checksum."
            }
        }
    }
    /// The notes for a promotion: bullets only when the file matches the record's checksum.
    static func read(_ dock: URL, record: PromotionRecord) -> (notes: [String], status: Status) {
        let data = FileManager.default.contents(atPath: dock.appendingPathComponent(fileName).path)
        guard !record.notesChecksumConflict else { return ([], .mismatched) }
        guard let expected = record.releaseNotesSHA256 else { return ([], .noChecksum) }
        guard let data else { return ([], .missing) }
        guard BundleTreeHash.hex(SHA256.hash(data: data)) == expected else { return ([], .mismatched) }
        return (bullets(String(decoding: data, as: UTF8.self)), .matched)
    }
}

/// The running app, as the checker sees it.
struct RunningBuild: Equatable, Sendable {
    var bundleID: String
    var revision: String
    var builtAt: Date?
    /// Its own bundle tree checksum, or nil when it couldn't be read.
    var treeSHA256: String?
    var version: String { builtAt.map(StagingVersion.name) ?? "Earlier build " + revision.prefix(7) }

    static func current(_ bundle: Bundle = .main) -> RunningBuild {
        let info = bundle.infoDictionary ?? [:]
        return RunningBuild(bundleID: bundle.bundleIdentifier ?? "", revision: info["SilkwireGitRevision"] as? String ?? "",
                            builtAt: (info["SilkwireBuiltAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) },
                            treeSHA256: try? BundleTreeHash.sha256(bundle.bundleURL))
    }
}

/// A build that passed every rule, exactly as the person saw it. Clicking Update & Restart hands
/// this value to delivery; nothing looks up "latest" again.
struct VerifiedRelease: Equatable, Sendable, Identifiable {
    var id: String { bundleTreeSHA256 }
    var channel: String
    var appURL: URL
    var recordURL: URL
    /// SHA-256 of the WHATS-HERE.txt bytes that approved it.
    var recordSHA256: String
    /// From promotion, and equal to the bundle's bytes when checked.
    var bundleTreeSHA256: String
    var revision: String
    var builtAt: Date
    /// Every bullet in RELEASE-NOTES.md (Learn more); the window shows the first five. Empty unless
    /// the file matched the record's "Release notes SHA-256:".
    var notes: [String]
    var notesStatus: ReleaseNotes.Status
    var approvalLine: String
    var version: String { StagingVersion.name(builtAt) }
    var highlights: [String] { Array(notes.prefix(ReleaseNotes.shown)) }
}

enum UpdateCheck: Equatable {
    enum Quiet: Equatable {
        /// The approved promotion is the build that's running.
        case running
        /// The approved promotion was built no later than the running app (older apps aren't updates).
        case notNewer(version: String)
        /// The current promotion isn't approved; the approval line, word for word.
        case held(String)
        /// The current promotion is for a different app.
        case otherChannel(String)
    }
    /// A successful check with nothing newer: "You're up to date".
    case upToDate(Quiet)
    case available(VerifiedRelease)
    /// "Couldn't verify this update": installation stays off. The reason goes under Advanced.
    case couldNotVerify(String)
    /// The check itself failed: Retry.
    case failed(String)
}

/// Where the running channel's promotions are. Only Staging has one.
struct UpdateSource: Equatable, Sendable {
    static let recordName = "WHATS-HERE.txt"
    static let appName = "Silkwire Staging.app"
    var dock: URL
    var record: URL { dock.appendingPathComponent(Self.recordName) }
    var app: URL { dock.appendingPathComponent(Self.appName) }
    /// `~/Projects/silkwire/loading-dock`, or the folder in `silkwire.update.dock`.
    static func staging(defaults: UserDefaults = SilkwireDefaults.store) -> UpdateSource {
        if let path = defaults.string(forKey: "silkwire.update.dock"), path.hasPrefix("/") { return UpdateSource(dock: URL(fileURLWithPath: path, isDirectory: true)) }
        return UpdateSource(dock: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projects/silkwire/loading-dock", isDirectory: true))
    }

    /// The whole rule set. Reads only `record`, `app` and RELEASE-NOTES.md in `dock`.
    func check(running: RunningBuild) -> UpdateCheck {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dock.path, isDirectory: &isFolder), isFolder.boolValue else {
            return .failed("The loading dock isn't there (\(dock.path)).")
        }
        guard let data = FileManager.default.contents(atPath: record.path) else {
            return .failed("The loading dock has no readable \(Self.recordName).")
        }
        let promotion = PromotionRecord.parse(data)
        if let channel = promotion.channel, channel != running.bundleID { return .upToDate(.otherChannel(channel)) }
        guard promotion.approved else { return .upToDate(.held(promotion.approvalLine ?? "The record doesn't say it's OK to update.")) }
        guard !promotion.checksumConflict else { return .couldNotVerify("The record names more than one bundle checksum.") }
        guard let expected = promotion.bundleTreeSHA256 else { return .couldNotVerify("The record has no bundle checksum, so the app beside it can't be checked.") }
        if expected == running.treeSHA256 { return .upToDate(.running) }
        let found: String
        do { found = try BundleTreeHash.sha256(app) }
        catch let error as BundleTreeHash.Unverifiable { return .couldNotVerify(error.reason) }
        catch { return .couldNotVerify("Couldn't read the app beside the record.") }
        guard found == expected else {
            return .couldNotVerify("The app in the loading dock isn't the approved bundle (checksum \(found.prefix(12))…, approved \(expected.prefix(12))…).")
        }
        // The bytes are the approved ones, so its Info.plist can be believed from here on.
        guard let plistData = FileManager.default.contents(atPath: app.appendingPathComponent("Contents/Info.plist").path),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            return .couldNotVerify("The approved app has no readable Info.plist.")
        }
        let bundleID = plist["CFBundleIdentifier"] as? String ?? ""
        if let channel = promotion.channel, channel != bundleID { return .couldNotVerify("The record and the app disagree about which app this is.") }
        guard bundleID == running.bundleID else { return .upToDate(.otherChannel(bundleID)) }
        let revision = plist["SilkwireGitRevision"] as? String ?? ""
        if let recorded = promotion.revision, recorded != revision { return .couldNotVerify("The record and the app name different commits.") }
        guard let builtAt = (plist["SilkwireBuiltAt"] as? String).flatMap({ ISO8601DateFormatter().date(from: $0) }) else {
            return .couldNotVerify("The approved app doesn't say when it was built, so it has no version.")
        }
        if let recorded = promotion.builtAt, recorded != builtAt { return .couldNotVerify("The record and the app give different build times.") }
        if let current = running.builtAt, builtAt <= current { return .upToDate(.notNewer(version: StagingVersion.name(builtAt))) }
        let notes = ReleaseNotes.read(dock, record: promotion)
        return .available(VerifiedRelease(channel: bundleID, appURL: app, recordURL: record, recordSHA256: promotion.sha256,
                                          bundleTreeSHA256: expected, revision: revision, builtAt: builtAt,
                                          notes: notes.notes, notesStatus: notes.status, approvalLine: promotion.approvalLine ?? ""))
    }

    /// What Update & Restart finds when it looks again at the release on screen.
    enum Recheck: Equatable {
        /// The record still approves this exact checksum, and the bundle still has it.
        case stillApproved
        /// The record no longer approves anything (a hold): its approval line, word for word.
        case withdrawn(String)
        /// The record now approves a different bundle. It is never substituted.
        case replaced
        /// The record or the bundle can't be read or checked.
        case couldNotVerify(String)
    }
    /// Looks again at the CURRENT record for `release`: is this exact checksum still approved for
    /// this channel, and are the bytes still the approved ones? Never picks another build.
    func recheck(_ release: VerifiedRelease) -> Recheck {
        guard let data = FileManager.default.contents(atPath: release.recordURL.path) else { return .couldNotVerify("The loading dock's \(Self.recordName) can't be read now.") }
        let promotion = PromotionRecord.parse(data)
        if let channel = promotion.channel, channel != release.channel { return .replaced }
        guard promotion.approved else { return .withdrawn(promotion.approvalLine ?? "The record no longer says it's OK to update.") }
        guard !promotion.checksumConflict, let expected = promotion.bundleTreeSHA256 else { return .couldNotVerify("The record no longer names one bundle checksum.") }
        guard expected == release.bundleTreeSHA256 else { return .replaced }
        if let revision = promotion.revision, revision != release.revision { return .couldNotVerify("The record now names a different commit for this bundle.") }
        let found: String
        do { found = try BundleTreeHash.sha256(release.appURL) }
        catch let error as BundleTreeHash.Unverifiable { return .couldNotVerify(error.reason) }
        catch { return .couldNotVerify("Couldn't read the app beside the record.") }
        return found == expected ? .stillApproved : .couldNotVerify("The app in the loading dock changed after it was checked.")
    }
}
