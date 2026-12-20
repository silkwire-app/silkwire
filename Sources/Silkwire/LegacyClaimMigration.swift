import Foundation
import CryptoKit
import Darwin

/// Imports host-owned old boards; never moves or edits those source records.
/// A pending barrier protects admission while repository identities are resolved.
/// Imported records and completed-board digests then commit in ONE ledger write.
final class LegacyClaimMigration {
    static let unresolvedRepository = "legacy:unresolved-source"
    struct Origin: Codable {
        let roomID: String
        let taskID: String
        let board: String
        let originalStatus: String
        let reason: String
    }
    struct Room {
        let id: UUID
        let projectID: UUID?
        let name: String
        let grants: [NativeProjectFolderGrant]
        let cards: [BackgroundJobCard]
    }
    struct Board {
        let path: URL
        let roomID: UUID
        let digest: String
        let tasks: [WorkspaceTask]
    }
    struct HistoryArchive: Codable { let digest: String }
    enum Boundary { case barrierSaved, preparedBoard(Int), beforeCommit, committed }
    private struct JobDocument: Decodable { let version: Int; let conversationID: UUID; let snapshot: BackgroundWorkSnapshot }
    private struct ArchiveDocument: Decodable { let version: Int; let conversationID: UUID; let entries: [BackgroundWorkArchiveEntry] }
    private let claims: RepositoryClaims
    private let storage: URL
    private let jobs: URL
    private let rooms: [String:Room]
    private let boundary: (Boundary) throws -> Void
    init(claims: RepositoryClaims, storage: URL, jobs: URL, rooms: [Room], boundary: @escaping (Boundary) throws -> Void = { _ in }) {
        self.claims = claims; self.storage = storage; self.jobs = jobs
        self.rooms = Dictionary(uniqueKeysWithValues:rooms.map {($0.id.uuidString.lowercased(),$0)})
        self.boundary = boundary
    }
    static func hash(_ data: Data) -> String { SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined() }
    /// Only host-selected directories and bounded regular files, never links.
    static func read(_ file: URL, limit: Int = 262144) throws -> Data? {
        var directory = file.deletingLastPathComponent()
        while directory.path != "/" {
            var info = stat()
            if lstat(directory.path,&info) != 0 {
                if errno == ENOENT { return nil }; throw nativeFailure("Old task metadata directory is unreadable.")
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw nativeFailure("Linked old task metadata is refused.") }
            directory.deleteLastPathComponent()
        }
        let fd = open(file.path,O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 { if errno == ENOENT { return nil };throw nativeFailure("Old task metadata could not be opened.") };defer {close(fd)}
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size <= limit else { throw nativeFailure("Unsafe old task metadata; its claims were not discarded.") }
        var data = Data(), buffer = [UInt8](repeating:0,count:16384)
        while true { let n = Darwin.read(fd,&buffer,buffer.count);if n == 0 {break};guard n > 0, data.count+n <= limit else {throw nativeFailure("Old task metadata could not be read safely.")};data.append(contentsOf:buffer.prefix(n)) }
        return data
    }
    static func boards(in storage: URL) throws -> [Board] {
        var info = stat()
        guard lstat(storage.path,&info) == 0 else { if errno == ENOENT { return [] };throw nativeFailure("Old task-board storage is unreadable.") }
        guard info.st_mode & S_IFMT == S_IFDIR else {throw nativeFailure("Linked old task-board storage is refused.")}
        let root = try NativeTemporaryDirectory.canonical(storage)
        let children = try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
        var result: [Board] = []
        for room in children.sorted(by:{$0.lastPathComponent < $1.lastPathComponent}) {
            guard let id = UUID(uuidString:room.lastPathComponent) else {continue}
            let file = room.appendingPathComponent("task-board.json")
            guard let bytes = try read(file) else {continue}
            let tasks = try JSONDecoder().decode([WorkspaceTask].self,from:bytes)
            guard tasks.count <= 80, Set(tasks.map(\.id)).count == tasks.count else { throw nativeFailure("Invalid old task board; no claims were discarded.") }
            result.append(.init(path:file,roomID:id,digest:hash(bytes),tasks:tasks))
        }
        return result
    }
    private func jobEvidence(_ room: UUID) throws -> (items:[BackgroundWorkItem], uncertain:Bool) {
        let base = jobs.appendingPathComponent(room.uuidString.lowercased()).appendingPathComponent("ledger")
        let primary = try Self.read(base.appendingPathComponent("background-work.json"),limit:2_097_152)
        let backup = try Self.read(base.appendingPathComponent("background-work.previous.json"),limit:2_097_152)
        let archive = try Self.read(base.appendingPathComponent("background-work.archive.json"),limit:2_097_152)
        do {
            var items: [BackgroundWorkItem] = []
            if let primary {
                let document = try JSONDecoder().decode(JobDocument.self,from:primary)
                guard document.version == 1, document.conversationID == room, document.snapshot.items.allSatisfy({$0.scope.conversationID == room}) else {throw BackgroundWorkError.invalidSnapshot}
                items = document.snapshot.items
            } else if backup != nil { return ([],true) }
            if let archive {
                let document = try JSONDecoder().decode(ArchiveDocument.self,from:archive)
                guard document.version == 1, document.conversationID == room else {throw BackgroundWorkError.invalidSnapshot}
                let known = Set(items.map(\.id));items += document.entries.map(\.item).filter {!known.contains($0.id)}
            }
            return (items,false)
        } catch { return ([],true) } // Keep holds when a job journal cannot establish an end.
    }
    private func receipt(_ old: WorkspaceTask, board: Board) throws -> [String:Any]? {
        guard agents.contains(old.owner), let raw = old.workspaceID, let id = UUID(uuidString:raw) else {return nil}
        let file = board.path.deletingLastPathComponent().appendingPathComponent(old.owner).appendingPathComponent(id.uuidString).appendingPathComponent("receipt.json")
        guard let data = try Self.read(file,limit:2_097_152) else {return nil}
        guard let value = try JSONSerialization.jsonObject(with:data) as? [String:Any], (value["id"] as? String).flatMap(UUID.init(uuidString:)) == id, value["owner"] as? String == old.owner else {throw nativeFailure("An old workspace receipt does not match its task.")}
        return value
    }
    private func unresolved(_ old: WorkspaceTask, receipt: [String:Any]?, room: Room?, evidence: (items:[BackgroundWorkItem],uncertain:Bool)) -> String? {
        guard !old.reservesPaths else {return "Unfinished old task. Recovery proof is required before its files can be released."}
        if old.workspaceID != nil && receipt?["finishedAt"] == nil { return "The old task has no final workspace receipt; its worker may still be writing." }
        if receipt?["physicalExitUnconfirmed"] as? Bool == true || receipt?["receiptSaveFailed"] as? Bool == true || receipt?["ownershipState"] as? String == "needs-review" { return "Old worker exit or final save is uncertain. Its file hold was preserved." }
        // Only the host's persisted exit verifier result is affirmative proof.
        // A terminal label, timestamp, empty job list or missing uncertainty flag
        // cannot establish that a worker (including descendants) stopped writing.
        guard receipt?["physicalExitConfirmed"] as? Bool == true, receipt?["finishedAt"] != nil else {
            return "The old task says finished, but verified worker shutdown was not saved. Its files remain held for recovery."
        }
        if evidence.uncertain && old.workspaceID != nil {return "The old background job journal is incomplete or unreadable. Its file hold was preserved."}
        let workspace = old.workspaceID.flatMap(UUID.init(uuidString:))
        if let workspace {
            for item in evidence.items where item.scope.workspaceID == workspace {
                let ended = item.state == .completed || item.state == .cancelled && item.pendingStepID == nil && item.hostCompletionID != nil
                // The foreground receipt does not prove a separate background
                // worker exited. Older job journals have no persisted exit proof.
                if !ended { return "An old background job is unfinished or uncertain even though its foreground task says finished." }
                return "The old background job has no persisted verified worker shutdown proof. Its files remain held for recovery."
            }
            if (room?.cards ?? []).contains(where:{$0.workspaceID == workspace}) {
                // Even a completed card with an empty last poll is not a saved
                // worker-exit verifier result. Never substitute the foreground
                // receipt's proof for the separate background worker's shutdown.
                return "The saved background job card does not prove that its separate worker stopped. Its files remain held for recovery."
            }
        }
        return nil
    }
    private func binding(_ old: WorkspaceTask, receipt: [String:Any]?, room: Room?) async -> (RepositoryClaimSource?,[String],String?) {
        let grant = room?.grants.first {$0.id.lowercased() == old.folderID.lowercased()}
        let grantRoot = grant.flatMap {try? NativeTemporaryDirectory.canonical($0.root)}
        let savedGrant = receipt?["sourceGrant"] as? [String:String]
        var sourceURL: URL?
        if let path = receipt?["sourcePath"] as? String, let grant, let grantRoot,
           savedGrant?["id"]?.lowercased() == grant.id.lowercased(), let savedRoot = savedGrant?["root"],
           (try? NativeTemporaryDirectory.canonical(URL(fileURLWithPath:savedRoot))) == grantRoot {
            if let root = try? NativeTemporaryDirectory.canonical(URL(fileURLWithPath:path)), root.path == grantRoot.path || root.path.hasPrefix(grantRoot.path + "/") {sourceURL = root}
        } else { sourceURL = grantRoot }
        // Private site sources are host-owned, never an agent-supplied path.
        if sourceURL == nil, old.folderID.hasPrefix("site:"), let path = receipt?["sourcePath"] as? String {
            let expected = storage.appendingPathComponent((room?.id ?? UUID()).uuidString.lowercased()).appendingPathComponent("Site Sources").appendingPathComponent(String(old.folderID.dropFirst(5)))
            if let canonical = try? NativeTemporaryDirectory.canonical(expected), (try? NativeTemporaryDirectory.canonical(URL(fileURLWithPath:path))) == canonical {sourceURL = canonical}
        }
        // An old board can survive a lost receipt. Its host-selected grant and
        // relative paths can still identify one repository inside a parent grant.
        // Require ALL scopes to resolve to that same root; never guess among repos.
        if receipt == nil, let grantRoot, sourceURL == grantRoot, (try? await claims.source(grantRoot)) == nil {
            var inferred: [RepositoryClaimSource] = []
            for path in old.paths {
                guard let relative = try? RepositoryClaims.scope(path,source:grantRoot), !relative.isEmpty else {inferred = [];break}
                var candidate = grantRoot.appendingPathComponent(relative)
                var found: RepositoryClaimSource?
                while candidate.path.hasPrefix(grantRoot.path + "/") {
                    if let value = try? await claims.source(candidate) {found = value;break}
                    candidate.deleteLastPathComponent()
                }
                guard let found, found.root.hasPrefix(grantRoot.path + "/") else {inferred = [];break}
                inferred.append(found)
            }
            if inferred.count == old.paths.count, let first = inferred.first, inferred.allSatisfy({$0.root == first.root && $0.repository == first.repository}) {sourceURL = URL(fileURLWithPath:first.root)}
        }
        guard let url = sourceURL, let source = try? await claims.source(url) else {return (nil,[""],"The old source repository cannot be identified. This recovery hold conservatively blocks new work until its origin is reconciled.")}
        do {
            var paths = try (old.paths.isEmpty ? [""] : old.paths).map {try RepositoryClaims.scope($0,source:nil)}
            if let grantRoot {
                let base = grantRoot.path, root = url.path
                if root.hasPrefix(base + "/") {
                    let prefix = try RepositoryClaims.scope(String(root.dropFirst(base.count+1)),source:nil)
                    paths = try paths.map { path in
                        if path == prefix || path.isEmpty {return ""}
                        guard path.hasPrefix(prefix + "/") else {throw BackgroundWorkError.invalidInput}
                        return String(path.dropFirst(prefix.count+1))
                    }
                }
            }
            let validated = try source.scopes(paths)
            return (source,Array(Set(validated)).sorted(),nil)
        } catch {return (source,[""],"The old file scope cannot be reconstructed exactly; the whole repository remains held for recovery.")}
    }
    func run() async throws {
        let boards = try Self.boards(in:storage)
        guard !boards.isEmpty else {return}
        let namespace = try NativeTemporaryDirectory.canonical(storage).path
        let fingerprint = Self.hash(Data(boards.map {$0.path.path + ":" + $0.digest}.joined(separator:"\n").utf8))
        let needed = try claims.transaction { state -> Bool in
            if boards.allSatisfy({state.legacyBoards?[$0.path.path] == $0.digest}) && state.legacyPending?[namespace] == nil {return false}
            state.version = 2
            var pending = state.legacyPending ?? [:];pending[namespace] = fingerprint;state.legacyPending = pending
            return true
        }
        guard needed else {return}
        try boundary(.barrierSaved)
        var records: [WorkspaceTask] = [], sources: [String:[RepositoryClaimSource]] = [:], histories: [String:[HistoryArchive]] = [:]
        let encoder = JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        for (index,board) in boards.enumerated() {
            let roomKey = board.roomID.uuidString.lowercased(), room = rooms[roomKey]
            let jobs = try jobEvidence(board.roomID)
            var history: [WorkspaceTask] = []
            for old in board.tasks {
                let saved = try receipt(old,board:board)
                let reason = unresolved(old,receipt:saved,room:room,evidence:jobs)
                var record = old;record.legacyHistory = reason == nil;record.canonicalScopes = true
                record.roomID = roomKey;record.roomName = room?.name ?? "Room " + roomKey;record.projectID = room?.projectID?.uuidString.lowercased()
                var originReason = reason ?? "Finished old task, retained as read-only history."
                if reason != nil {
                    let (source,paths,issue) = await binding(old,receipt:saved,room:room)
                    record.repositoryID = source?.repository ?? Self.unresolvedRepository;record.paths = paths;record.status = "recovery"
                    if let issue {originReason += " " + issue}
                    if let source, let project = record.projectID { sources[project,default:[]].append(source) }
                } else {record.repositoryID = "legacy-history:" + (record.projectID ?? roomKey) + ":" + old.folderID;record.status = "history"}
                // Stable across process restarts AND copies of the same old room. A
                // changed record imports a new revision; it cannot erase a prior hold.
                let keyData = try encoder.encode(old)
                let identity = Self.hash(Data((roomKey + ":" + old.id + ":" + (record.repositoryID ?? "") + ":" + record.paths.joined(separator:"\n") + ":" + String(record.legacyHistory!)).utf8) + keyData)
                record.id = "legacy-" + identity;record.generation = "legacy-generation-" + identity
                record.legacyOrigin = .init(roomID:roomKey,taskID:old.id,board:board.path.path,originalStatus:old.status,reason:originReason)
                record.workers = reason == nil ? [:] : ["legacy:" + identity:.init(session:"legacy-upgrade",pid:0,finished:false,uncertain:true,outcome:nil)]
                record.releaseCount = 0
                if record.legacyHistory == true {history.append(record)} else {records.append(record)}
            }
            if !history.isEmpty {histories[roomKey,default:[]].append(try saveHistory(history))}
            try boundary(.preparedBoard(index))
        }
        try boundary(.beforeCommit)
        try claims.transaction { state in
            // Revalidate ALL source bytes under the commit lock. A changing old
            // writer cannot make a partial scan appear complete.
            let fresh = try Self.boards(in:storage)
            guard fresh.map(\.digest) == boards.map(\.digest), fresh.map({$0.path.path}) == boards.map({$0.path.path}) else {throw nativeFailure("An old task board changed during upgrade. Retry; no imported hold was discarded.")}
            let known = Set(state.tasks.map(\.id)), additions = records.filter {!known.contains($0.id)}
            guard state.tasks.count + additions.count <= 4096 else {throw nativeFailure("Shared claim history is full. Upgrade remains held; no old records were discarded.")}
            state.tasks += additions;state.version = 2
            var archiveIndex = state.legacyHistory ?? [:]
            for (room,archives) in histories {
                let prior = archiveIndex[room] ?? [], digests = Set(prior.map(\.digest))
                archiveIndex[room] = prior + archives.filter {!digests.contains($0.digest)}
            }
            state.legacyHistory = archiveIndex
            var completed = state.legacyBoards ?? [:];for board in boards {completed[board.path.path] = board.digest};state.legacyBoards = completed
            var pending = state.legacyPending ?? [:];pending.removeValue(forKey:namespace);state.legacyPending = pending
            var bindings = state.projectRepositories ?? [:]
            for (project,items) in sources {bindings[project] = Array(Set((bindings[project] ?? []) + items.map(\.repository))).sorted()};state.projectRepositories = bindings
        }
        try boundary(.committed)
    }
    private func saveHistory(_ records: [WorkspaceTask]) throws -> HistoryArchive {
        let encoder = JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(records), digest = Self.hash(data)
        let directory = try NativeTemporaryDirectory.canonical(claims.root).appendingPathComponent("Legacy History")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let file = directory.appendingPathComponent(digest + ".json")
        if let existing = try Self.read(file,limit:1_048_576) {guard existing == data else {throw nativeFailure("Legacy history archive changed unexpectedly.")};return .init(digest:digest)}
        let temporary = directory.appendingPathComponent(".history-" + UUID().uuidString)
        let fd = open(temporary.path,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard fd >= 0 else {throw nativeFailure("Cannot save legacy task history.")};defer {close(fd);unlink(temporary.path)}
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {let n = write(fd,bytes.baseAddress!.advanced(by:offset),bytes.count-offset);guard n > 0 else {throw nativeFailure("Cannot save legacy task history.")};offset += n}
        }
        guard fsync(fd) == 0, rename(temporary.path,file.path) == 0 else {throw nativeFailure("Cannot persist legacy task history.")}
        let dir = open(directory.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);guard dir >= 0 else {throw nativeFailure("Cannot sync legacy history directory.")};defer {close(dir)}
        guard fsync(dir) == 0 else {throw nativeFailure("Cannot sync legacy history directory.")}
        return .init(digest:digest)
    }
    static func history(_ archive: HistoryArchive, root: URL) throws -> [WorkspaceTask] {
        guard archive.digest.range(of:"^[a-f0-9]{64}$",options:.regularExpression) != nil else {throw nativeFailure("Invalid legacy history reference.")}
        let file = try NativeTemporaryDirectory.canonical(root).appendingPathComponent("Legacy History").appendingPathComponent(archive.digest + ".json")
        guard let data = try read(file,limit:1_048_576), hash(data) == archive.digest else {throw nativeFailure("Read-only legacy history is unavailable. Active file holds have not been released.")}
        let tasks = try JSONDecoder().decode([WorkspaceTask].self,from:data)
        guard tasks.count <= 80, tasks.allSatisfy({$0.legacyHistory == true && !$0.reservesPaths}) else {throw nativeFailure("Invalid read-only legacy history.")}
        return tasks
    }
    static func conflictMessage(for task: WorkspaceTask, in tasks: [WorkspaceTask]) -> String? {
        guard task.reservesPaths else {return nil}
        let peers = tasks.filter {$0.id != task.id && $0.reservesPaths && ($0.repositoryID == task.repositoryID || $0.repositoryID == unresolvedRepository || task.repositoryID == unresolvedRepository) && WorkspaceTaskBoard.overlaps($0.paths,task.paths)}
        guard !peers.isEmpty, task.legacyOrigin != nil || peers.contains(where:{$0.legacyOrigin != nil}) else {return nil}
        let holders = ([task]+peers).sorted {($0.roomName ?? "") + $0.owner < ($1.roomName ?? "") + $1.owner}.map {"\(names[$0.owner] ?? $0.owner) in room “\($0.roomName ?? $0.roomID ?? "Unknown room")”"}
        return "Conflicting old file claims: " + holders.joined(separator:"; ") + ". Both records are preserved. No owner was selected; overlapping work is blocked until host reconciliation."
    }
}
