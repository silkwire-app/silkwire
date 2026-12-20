import Foundation
import Darwin

// Forge phase 1 (Dec 15–16): target releases, the combined-build record and Next Build.
//
// "Included" is read from code, never ticked by hand. A combined-build record is made while a
// build is assembled, from that build: its identity comes from the built app's own Info.plist
// and bundle checksum (the same build-identity fields the updater and installer read), and a
// card is listed only when its reviewed change (from the workspace base to the revision the
// independent review approved, as the feature-delivery receipt records them) is present in the
// commit being packaged, as Git reports it from commit objects. A reverted change isn't present
// even though its commit stays in the history. Nothing here takes a list of cards from a person,
// and a card's name never counts.

/// Release names on cards ("Beta 15", "Beta 16"), in the order they ship.
enum ForgeRelease {
    static let maximumLength = 40

    /// One line, no spaces at either end, at most `maximumLength` characters; nil when empty.
    static func normalized(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumLength,
              !trimmed.contains(where: { $0.isNewline || ($0.isASCII && $0.asciiValue! < 32) }) else { return nil }
        return trimmed
    }
    /// "Beta 9" before "Beta 15": numbers inside names compare as numbers.
    static func precedes(_ left: String, _ right: String) -> Bool {
        left.localizedStandardCompare(right) == .orderedAscending
    }
    /// The releases cards are planned for, in shipping order. Parked cards are Later and
    /// installed cards have shipped, so neither keeps a release in Next Build.
    static func planned(_ items: [FeatureItem]) -> [String] {
        Array(Set(items.filter { !$0.isParked && !$0.isInstalled }.compactMap(\.targetRelease))).sorted(by: precedes)
    }
}

/// One combined build of a release, as assembled. Saved in the library, oldest first.
struct CombinedBuildRecord: Codable, Equatable, Identifiable, Sendable {
    /// The exact build, read from the app bundle that was built.
    struct Build: Codable, Equatable, Sendable {
        /// SilkwireGitRevision: the commit the app was built from.
        var commit: String
        var bundleID: String
        /// SilkwireEdition ("beta", "staging").
        var edition: String
        var version: String
        /// CFBundleVersion.
        var buildNumber: String
        var builtAt: Date?
        /// SHA-256 of the app bundle tree (BundleTreeHash).
        var treeSHA256: String
    }
    /// A card the build contains: its Project, its card ID and the revision that passed review,
    /// with the base that review's change was made on (the change checked is base → revision).
    struct Card: Codable, Equatable, Hashable, Sendable {
        var projectID: UUID
        var cardID: String
        var reviewedRevision: String
        var reviewBase: String?
    }
    var id = UUID()
    var release: String
    /// Build N of this release, counted from 1 in the order builds were recorded.
    var number: Int
    var recordedAt: Date
    var build: Build
    var cards: [Card]

    func contains(project: UUID, card: String) -> Card? { cards.first { $0.projectID == project && $0.cardID == card } }
}

/// What Next Build calls each feature planned for its release.
enum NextBuildLabel: String, Equatable, Sendable {
    case proposed = "Proposed", readyToInclude = "Ready to include", included = "Included"
}

extension FeatureItem {
    /// Passed independent review: Ready for you or later.
    var passedReview: Bool { status == .readyToTest || status == .done }
    /// The revision the review approved, once the card passed review.
    var reviewedRevision: String? { passedReview ? candidateRevision.flatMap { FeatureRules.validHead($0) ? $0 : nil } : nil }
}

/// Builds the record from the build itself. A wrong or unreadable build, an unknown commit or
/// a Git failure refuses the whole record: no record is better than a guessed one.
enum CombinedBuildAssembly {
    /// What the assembly asks the repository. Both read commit objects only, never working files.
    struct Source {
        /// Throws unless `commit` is a commit in the repository.
        var requireCommit: (_ commit: String) throws -> Void
        /// Is the reviewed change present in `commit`? Thrown errors refuse the record.
        var includes: (_ change: ReviewedChange, _ commit: String) throws -> Bool
    }
    /// The card's reviewed change, from its existing feature-delivery records, or nil when they
    /// can't show one. A card with no reviewed change is never listed.
    typealias Change = (_ projectID: UUID, _ item: FeatureItem) -> ReviewedChange?

    /// The build's identity, from the built app's Info.plist and its bundle checksum.
    static func identity(app: URL) throws -> CombinedBuildRecord.Build {
        let data: Data
        do { data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")) }
        catch { throw nativeFailure("The combined build can't be read: \(app.lastPathComponent) has no readable Info.plist.") }
        guard let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw nativeFailure("The combined build can't be read: its Info.plist isn't a property list.")
        }
        let commit = (info["SilkwireGitRevision"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard commit.count == 40, FeatureRules.validHead(commit) else {
            throw nativeFailure("The combined build doesn't name the full commit it was built from (SilkwireGitRevision).")
        }
        guard info["SilkwireSourceStatus"] as? String == "clean" else {
            throw nativeFailure("The combined build was made from source with uncommitted changes, so its commit doesn't say what's in it. Build it again from a clean checkout.")
        }
        let tree: String
        do { tree = try BundleTreeHash.sha256(app) }
        catch { throw nativeFailure("The combined build's bundle checksum can't be taken: \((error as? BundleTreeHash.Unverifiable)?.reason ?? error.localizedDescription)") }
        return .init(commit: commit, bundleID: info["CFBundleIdentifier"] as? String ?? "",
                     edition: info[AppEdition.infoKey] as? String ?? "", version: info["CFBundleShortVersionString"] as? String ?? "",
                     buildNumber: info["CFBundleVersion"] as? String ?? "",
                     builtAt: (info["SilkwireBuiltAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }, treeSHA256: tree)
    }

    /// The cards a build contains, from every Project's board: each card planned for `release`
    /// that passed review and isn't parked, whose reviewed change is present in the build commit.
    static func cards(release: String, boards: [FeatureBoard], commit: String, source: Source, change: Change) throws -> [CombinedBuildRecord.Card] {
        var found: [CombinedBuildRecord.Card] = []
        for board in boards.sorted(by: { $0.projectID.uuidString < $1.projectID.uuidString }) {
            // Parked cards are Later: they aren't planned for this release, so they aren't counted in it.
            for item in board.items.sorted(by: { $0.id < $1.id }) where item.targetRelease == release && !item.isParked {
                guard let revision = item.reviewedRevision, let reviewed = change(board.projectID, item), reviewed.revision == revision else { continue }
                if try source.includes(reviewed, commit) {
                    found.append(.init(projectID: board.projectID, cardID: item.id, reviewedRevision: revision, reviewBase: reviewed.base))
                }
            }
        }
        return found
    }

    static func record(release: String, app: URL, boards: [FeatureBoard], number: Int, at: Date = Date(), source: Source, change: Change) throws -> CombinedBuildRecord {
        guard let name = ForgeRelease.normalized(release), name == release else { throw nativeFailure("Name the release the build is for, like “Beta 15”.") }
        let build = try identity(app: app)
        // The build's commit must be in the repository even when no card qualifies.
        try source.requireCommit(build.commit)
        // Whole seconds, as the record is saved.
        return .init(release: name, number: number, recordedAt: Date(timeIntervalSince1970: at.timeIntervalSince1970.rounded(.down)), build: build,
                     cards: try cards(release: name, boards: boards, commit: build.commit, source: source, change: change))
    }

    /// A card's reviewed change from its existing records: the finished candidate receipt for the
    /// exact reviewed revision (FeatureRules.candidate), its independent approval at that revision
    /// (FeatureRules.approval), and the workspace base the receipt's transfer was made on.
    @MainActor static func reviewedChange(_ item: FeatureItem, context: FeatureHostContext) -> ReviewedChange? {
        guard let revision = item.reviewedRevision,
              let receipt = try? FeatureRules.candidate(item, context: context),
              (try? FeatureRules.approval(item, receipt: receipt, context: context)) != nil,
              let transfer = receipt["transfer"] as? [String: Any], transfer["headCommit"] as? String == revision,
              let base = transfer["baseCommit"] as? String, FeatureRules.validHead(base), base != revision else { return nil }
        return ReviewedChange(base: base, revision: revision)
    }

    /// Git's answers, in the repository the build was assembled from, read from commit objects
    /// only. A reviewed change is present in a build commit when
    ///  1. the reviewed revision is in the commit's history (`merge-base --is-ancestor`), and
    ///  2. merging the change (base → reviewed revision) into the commit, three ways in memory
    ///     (`merge-tree --write-tree --merge-base`), is clean and leaves the commit's tree exactly
    ///     as it is: everything the change did is already there.
    /// A change that was reverted afterwards fails 2, though its commit is still in the history;
    /// an unrelated later edit, even to the same file, doesn't. A later edit to the very lines the
    /// change made also fails 2: the reviewed change is no longer there as reviewed.
    /// An unknown commit or any other Git failure refuses the record.
    static func git(repository: URL) -> Source {
        func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
            let job = Process(), pipe = Pipe()
            job.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            job.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-C", repository.path] + arguments
            job.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                               "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0"]
            job.standardOutput = pipe; job.standardError = FileHandle.nullDevice
            try job.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); job.waitUntilExit()
            return (job.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        var known: Set<String> = []
        func require(_ value: String) throws {
            guard !known.contains(value) else { return }
            guard FeatureRules.validHead(value), try run(["cat-file", "-e", value + "^{commit}"]).status == 0 else {
                throw nativeFailure("Git doesn't know commit \(String(value.prefix(12))) in \(repository.lastPathComponent). Record the build from the repository it was assembled in.")
            }
            known.insert(value)
        }
        return Source(requireCommit: require, includes: { change, commit in
            for value in [commit, change.revision, change.base] { try require(value) }
            switch try run(["merge-base", "--is-ancestor", change.revision, commit]).status {
            case 0: break
            case 1: return false
            default: throw nativeFailure("Git couldn't compare \(String(change.revision.prefix(12))) with the build commit.")
            }
            let merged = try run(["merge-tree", "--write-tree", "--no-messages", "--merge-base=" + change.base, commit, change.revision])
            switch merged.status {
            case 0: break
            case 1: return false   // the change conflicts with the build: not there as reviewed
            default: throw nativeFailure("Git couldn't check \(String(change.revision.prefix(12)))’s change against the build commit.")
            }
            let tree = try run(["rev-parse", commit + "^{tree}"])
            guard tree.status == 0 else { throw nativeFailure("Git couldn't read the build commit’s files.") }
            let result = merged.output.split(separator: "\n").first.map(String.init) ?? ""
            return !result.isEmpty && result == tree.output.trimmingCharacters(in: .whitespacesAndNewlines)
        })
    }
}

/// The change a card's review approved: from the workspace base it was made on to the reviewed revision.
struct ReviewedChange: Equatable, Hashable, Sendable {
    var base: String
    var revision: String
}

/// The library's combined-build records, oldest first: `Features/combined-builds.json`.
/// Append only; records are never edited. Locked like the boards beside it.
struct CombinedBuildLog: Sendable {
    static let name = "combined-builds.json"
    static let byteLimit = 8_388_608
    let folder: URL
    init(library: URL) { folder = library.appendingPathComponent("Features", isDirectory: true) }
    private var url: URL { folder.appendingPathComponent(Self.name) }

    private struct File: Codable { var schemaVersion = 1; var records: [CombinedBuildRecord] = [] }

    private func readUnlocked() throws -> [CombinedBuildRecord] {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 { if errno == ENOENT { return [] }; throw nativeFailure("Combined-build records could not be read.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1, info.st_size <= Self.byteLimit else {
            throw nativeFailure("Combined-build records are unsafe or too large.")
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let file = try decoder.decode(File.self, from: handle.readToEnd() ?? Data())
        guard file.schemaVersion == 1 else { throw nativeFailure("Unsupported combined-build records.") }
        return file.records
    }
    private func locked<T>(_ action: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard folder.standardizedFileURL.path == folder.resolvingSymlinksInPath().path else { throw nativeFailure("Forge storage cannot use links.") }
        let fd = open(folder.appendingPathComponent("combined-builds.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw nativeFailure("Combined-build lock unavailable.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw nativeFailure("Combined-build lock unavailable.") }
        defer { flock(fd, LOCK_UN) }
        return try action()
    }
    func read() throws -> [CombinedBuildRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try locked { try readUnlocked() }
    }
    /// Adds a record made by `make`, which gets the next build number for its release.
    @discardableResult func append(release: String, _ make: (Int) throws -> CombinedBuildRecord) throws -> CombinedBuildRecord {
        try locked {
            var records = try readUnlocked()
            let record = try make((records.filter { $0.release == release }.map(\.number).max() ?? 0) + 1)
            guard record.release == release else { throw nativeFailure("The record is for a different release.") }
            records.append(record)
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(File(records: records))
            guard data.count <= Self.byteLimit else { throw nativeFailure("Combined-build records are full.") }
            try data.write(to: url, options: .atomic)
            return record
        }
    }
    /// The latest record for a release: the one Next Build reads "Included" from.
    static func latest(_ records: [CombinedBuildRecord], release: String) -> CombinedBuildRecord? {
        records.filter { $0.release == release }.max { $0.number < $1.number }
    }
}

/// Next Build for one Project: the release after the last shipped one, its features with their
/// labels, and the release steps. Read only; nothing here changes a card.
struct NextBuildSummary: Equatable {
    struct Feature: Equatable, Identifiable {
        var id: String { item.id }
        var item: FeatureItem
        var label: NextBuildLabel
        var detail: String
    }
    struct Step: Equatable, Identifiable {
        var id: String { name }
        var name: String
        var owner: String
        var status: String
        var done: Bool
    }
    var release: String
    var record: CombinedBuildRecord?
    var features: [Feature]
    var later: String?
    var laterReady: Int
    var laterProposed: Int

    var included: Int { features.filter { $0.label == .included }.count }
    var ready: Int { features.filter { $0.label == .readyToInclude }.count }
    var proposed: Int { features.filter { $0.label == .proposed }.count }

    static func make(board: FeatureBoard, records: [CombinedBuildRecord]) -> NextBuildSummary? {
        let releases = ForgeRelease.planned(board.items)
        guard let release = releases.first else { return nil }
        let record = CombinedBuildLog.latest(records, release: release)
        let planned = board.ordered(board.items.filter { !$0.isParked && $0.targetRelease == release })
        let features = planned.map { item -> Feature in
            let label = label(item, projectID: board.projectID, record: record)
            return Feature(item: item, label: label, detail: detail(item, label: label, projectID: board.projectID, record: record))
        }
        let later = releases.dropFirst().first
        let laterItems = later.map { name in board.items.filter { !$0.isParked && $0.targetRelease == name } } ?? []
        return .init(release: release, record: record, features: features, later: later,
                     laterReady: laterItems.filter(\.passedReview).count, laterProposed: laterItems.filter { !$0.passedReview }.count)
    }

    /// Included only when the latest record for the release lists this Project's card at the
    /// exact revision that passed review. Passing review alone is never Included.
    static func label(_ item: FeatureItem, projectID: UUID, record: CombinedBuildRecord?) -> NextBuildLabel {
        guard let reviewed = item.reviewedRevision else { return .proposed }
        if let entry = record?.contains(project: projectID, card: item.id), entry.reviewedRevision == reviewed { return .included }
        return .readyToInclude
    }

    static func detail(_ item: FeatureItem, label: NextBuildLabel, projectID: UUID, record: CombinedBuildRecord?) -> String {
        switch label {
        case .included:
            return "In build \(record?.number ?? 0)."
        case .readyToInclude:
            guard let record else { return "Passed review. No combined build yet." }
            if let entry = record.contains(project: projectID, card: item.id) {
                return "Passed review again after build \(record.number), which has an earlier revision (\(entry.reviewedRevision.prefix(7)))."
            }
            return "Passed review. Not in build \(record.number)."
        case .proposed:
            return item.stageLabel + ". Not reviewed yet."
        }
    }

    /// Collapsed: "Beta 15 · 4 features ready · no combined build yet".
    var summaryLine: String {
        guard let record else {
            return Self.count(ready, "feature") + " ready · no combined build yet"
        }
        var parts = ["Build \(record.number) recorded", "\(included) included"]
        if ready > 0 { parts.append("\(ready) ready to include") }
        if proposed > 0 { parts.append("\(proposed) proposed") }
        return parts.joined(separator: " · ")
    }
    /// "Then: Beta 16 · 2 features ready", or nil when nothing is planned after this release.
    var thenLine: String? {
        guard let later else { return nil }
        if laterReady > 0 || laterProposed == 0 { return "Then: " + later + " · " + Self.count(laterReady, "feature") + " ready" }
        return "Then: " + later + " · " + Self.count(laterProposed, "feature") + " proposed, none ready"
    }

    /// Release-only steps: they belong to no card. Forge records only the combined build so far;
    /// the others say so rather than guess.
    var steps: [Step] {
        let combined: Step
        if let record {
            let short = String(record.build.commit.prefix(7))
            combined = .init(name: "Combined build", owner: "Team",
                             status: "Build \(record.number) · \(short) · \(record.cards.count == 1 ? "1 card" : "\(record.cards.count) cards") · " + record.recordedAt.formatted(date: .abbreviated, time: .shortened),
                             done: true)
        } else {
            combined = .init(name: "Combined build", owner: "Team", status: "No combined build recorded", done: false)
        }
        let waiting = record == nil ? "Waits for the combined build" : "Not recorded in Forge yet"
        return [combined,
                .init(name: "Key export", owner: "You", status: waiting, done: false),
                .init(name: "Signing", owner: "Team", status: record == nil ? waiting : "Not recorded in Forge yet · after your key export", done: false),
                .init(name: "Notarizing", owner: "Team", status: record == nil ? waiting : "Not recorded in Forge yet · after signing", done: false),
                .init(name: "Publish", owner: "You", status: record == nil ? waiting : "Not recorded in Forge yet · nothing is published without your okay", done: false)]
    }

    static func count(_ n: Int, _ noun: String) -> String { "\(n) " + (n == 1 ? noun : noun + "s") }
}

extension ConversationStore {
    /// Every Staging Project's Forge board in this library, read as saved.
    @MainActor func allForgeBoards() throws -> [FeatureBoard] {
        let root = directory.appendingPathComponent("Features")
        return try projects.map { try FeatureBoardFile(root: root, projectID: $0.id).read() }
    }

    /// Records a combined build while it is assembled: `app` is the built app, `repository` the
    /// Git repository it was built from. The build's identity and the cards it contains are read
    /// from those two, never typed in.
    /// `change` reads each card's reviewed change; by default from its host receipt and approval.
    @MainActor @discardableResult func recordCombinedBuild(release: String, app: URL, repository: URL, at: Date = Date(),
                                                           change: CombinedBuildAssembly.Change? = nil) throws -> CombinedBuildRecord {
        guard environment.staging else { throw nativeFailure("Forge is only in \(AppEdition.stagingWord)Projects.") }
        let boards = try allForgeBoards()
        let source = CombinedBuildAssembly.git(repository: repository)
        let reviewed = change ?? { [weak self] projectID, item in
            guard let self, let room = item.work?.roomID, let service = self.featuresService(project: projectID, room: room),
                  let context = try? service.context() else { return nil }
            return CombinedBuildAssembly.reviewedChange(item, context: context)
        }
        return try CombinedBuildLog(library: directory).append(release: release) { number in
            try CombinedBuildAssembly.record(release: release, app: app, boards: boards, number: number, at: at, source: source, change: reviewed)
        }
    }

    @MainActor func combinedBuildRecords() -> [CombinedBuildRecord] { (try? CombinedBuildLog(library: directory).read()) ?? [] }
}
