import Foundation
import Darwin

/// Host-only claim state. The repository key deliberately excludes Project/room IDs:
/// two Projects granting the same Git repository must share one exclusion domain.
struct RepositoryClaimSource: Codable, Equatable {
    let repository: String
    /// Canonical Git worktree root; scopes are stored relative to the original repository.
    let root: String
    var scopeRoot: String? = nil
    var prefix: String? = nil
    var rootPrefix: String? = nil
    func scopes(_ paths: [String]) throws -> [String] {
        let selected = scopeRoot ?? root
        return try (paths.isEmpty ? [""] : paths).map { path in
            let relative = try RepositoryClaims.scope(path,source:selected.isEmpty ? nil : URL(fileURLWithPath:selected))
            return [prefix ?? "",relative].filter {!$0.isEmpty}.joined(separator:"/")
        }
    }
}
struct RepositoryClaimFence: Codable, Equatable {
    let task: String
    let generation: String
    let worker: String
}
struct RepositoryClaimWorker: Codable, Equatable {
    var session: String
    var pid: Int32
    var finished = false
    var uncertain = false
    var outcome: String?
}

/// A synchronous, cross-process transaction. No provider/worker await occurs under
/// flock. Both conflict checking and insertion/transfer happen under this same lock.
final class RepositoryClaims {
    static let session = UUID().uuidString
    let root: URL
    private let session: String
    enum SaveBoundary: String { case beforeReplace, afterReplace }
    private let saveBoundary: (SaveBoundary) throws -> Void
    struct State: Codable {
        var version = 1
        var tasks: [WorkspaceTask] = []
        var aliases: [String: String] = [:]
        var aliasPrefixes: [String:String]?
        var projectRepositories: [String:[String]]?
        var legacyBoards: [String:String]?
        var legacyPending: [String:String]?
        var legacyHistory: [String:[LegacyClaimMigration.HistoryArchive]]?
    }
    init(root: URL, session: String = RepositoryClaims.session, saveBoundary: @escaping (SaveBoundary) throws -> Void = { _ in }) { self.root = root; self.session = session; self.saveBoundary = saveBoundary }
    static func directory(_ environment: WorkspaceEnvironment) -> URL {
        #if SILKWIRE_TEST_HARNESS
        // Only inside this test process's synthetic root (TestIsolation), or STOP.
        return TestIsolation.admit(environment.library.appendingPathComponent("Repository Claims"), "Repository Claims")
        #else
        // A throwaway diagnostic run keeps its claims in its own library too.
        // Silkwire Beta and disposable updater rehearsals keep claims in their own library (§2).
        if WorkspaceEnvironment.current.agentTest || WorkspaceEnvironment.current.remoteTest || WorkspaceEnvironment.current.diagnostic || AppEdition.isBeta || StagingInstaller.isUpdaterTestBuild {
            return environment.library.appendingPathComponent("Repository Claims")
        }
        // Working and Staging libraries cannot create independent exclusion domains
        // for the same repository. Private test bundles always use their own root.
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Silkwire Repository Claims")
        #endif
    }
    private func safe(_ fd: Int32, directory: Bool = false) throws {
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_uid == getuid(), (s.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG),
              directory || s.st_nlink == 1, s.st_mode & 0o077 == 0 else { throw nativeFailure("File claims are unavailable: unsafe ownership storage. Existing claims remain held.") }
    }
    func transaction<T>(_ body: (inout State) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
        let dir = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw nativeFailure("File claim storage is unavailable. Existing claims remain held.") }; defer { close(dir) }
        try safe(dir, directory:true)
        var created = false
        var lock = openat(dir,"claims.lock",O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        if lock >= 0 { created = true } else if errno == EEXIST { lock = openat(dir,"claims.lock",O_RDWR | O_NOFOLLOW | O_CLOEXEC) }
        guard lock >= 0 else { throw nativeFailure("File claim lock is unavailable.") }; defer { close(lock) }; try safe(lock)
        guard flock(lock,LOCK_EX) == 0 else { throw nativeFailure("File claim lock failed.") }; defer { flock(lock,LOCK_UN) }
        let fd = openat(dir,"claims.json",O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        var state: State
        if fd < 0 {
            guard errno == ENOENT, created else { throw nativeFailure("File claim records are missing. Recovery is required; nothing was freed.") }
            state = State()
        } else {
            defer { close(fd) }; try safe(fd)
            var s = stat(); guard fstat(fd,&s) == 0, s.st_size <= 4_194_304 else { throw nativeFailure("File claim records exceed their safe size.") }
            var bytes = Data(); var buffer = [UInt8](repeating:0,count:16384)
            while true { let n = read(fd,&buffer,buffer.count); if n == 0 { break }; guard n > 0, bytes.count+n <= 4_194_304 else { throw nativeFailure("Cannot read file claim records.") }; bytes.append(contentsOf:buffer.prefix(n)) }
            state = try JSONDecoder().decode(State.self,from:bytes)
        }
        guard (1...2).contains(state.version), state.tasks.count <= 4096, Set(state.tasks.map(\.id)).count == state.tasks.count else { throw nativeFailure("Invalid file claim records. Existing claims remain held.") }
        // A process disappearing is NOT proof that its worker descendants stopped.
        for i in state.tasks.indices where state.tasks[i].reservesPaths {
            if state.tasks[i].canonicalScopes != true {
                // Pre-fix shared ledgers did not save which grant root scopes
                // used. Keep their original records, but refuse the whole repo
                // until their workers verifiably exit or the host reconciles it.
                state.tasks[i].originalClaimPaths = state.tasks[i].paths
                state.tasks[i].paths = [""];state.tasks[i].status = "recovery";state.tasks[i].canonicalScopes = true
                state.tasks[i].scopeRecovery = "This older shared claim did not record its repository-relative root. The whole source remains held until verified worker shutdown or host reconciliation."
            }
            for worker in (state.tasks[i].workers ?? [:]).values where !worker.finished {
                if worker.uncertain || worker.session != session && (worker.pid == getpid() || kill(worker.pid,0) != 0 && errno == ESRCH) { state.tasks[i].status = "recovery" }
            }
        }
        let result = try body(&state)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state); guard data.count <= 4_194_304 else { throw nativeFailure("File claim storage is full; existing claims were preserved.") }
        let name = ".claims-" + UUID().uuidString
        let out = openat(dir,name,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard out >= 0 else { throw nativeFailure("Cannot save file claims.") }
        defer { close(out); unlinkat(dir,name,0) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count { let n = write(out,bytes.baseAddress!.advanced(by:offset),bytes.count-offset); guard n > 0 else { throw nativeFailure("Cannot save file claims.") }; offset += n }
        }
        guard fsync(out) == 0 else { throw nativeFailure("Cannot sync file claims.") }
        try saveBoundary(.beforeReplace)
        guard renameat(dir,name,dir,"claims.json") == 0, fsync(dir) == 0 else { throw nativeFailure("Cannot durably save file claims; recovery is required.") }
        try saveBoundary(.afterReplace)
        return result
    }
    func requireLegacyMigration(in storage: URL) throws {
        let boards = try LegacyClaimMigration.boards(in:storage)
        guard !boards.isEmpty else { return }
        try transaction { state in
            guard (state.legacyPending ?? [:]).isEmpty, boards.allSatisfy({state.legacyBoards?[$0.path.path] == $0.digest}) else {
                throw nativeFailure("Task-board upgrade is incomplete. Reopen this room to retry; old claims remain protected.")
            }
        }
    }
    private func requireMigrationComplete(_ state: State) throws {
        guard (state.legacyPending ?? [:]).isEmpty else { throw nativeFailure("Task-board upgrade is in progress or needs a retry. No new file claims can start until every old board is protected.") }
    }
    static func folded(_ value: String) -> String { value.precomposedStringWithCanonicalMapping.folding(options:[.caseInsensitive],locale:Locale(identifier:"en_US_POSIX")) }
    /// Normalize scope without following links, including links erased by `..`.
    static func scope(_ path: String, source: URL?) throws -> String {
        guard !path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\"), path.utf8.count <= 4096 else { throw nativeFailure("Use relative file or folder scopes.") }
        var parts: [String] = []
        for raw in path.split(separator:"/",omittingEmptySubsequences:true) {
            let part = String(raw)
            if part == "." { continue }
            if part == ".." { guard !parts.isEmpty else { throw nativeFailure("A file claim cannot leave its source.") }; parts.removeLast(); continue }
            guard !NativeScopedRoot.excluded(part) else { throw nativeFailure("Repository internals and protected paths cannot be claimed.") }
            if let source {
                var current = source
                for component in parts + [part] {
                    // Match existing spelling even on a case-sensitive volume. A scope
                    // cannot evade link checks using a case alias of a real path.
                    let matches = (try? FileManager.default.contentsOfDirectory(atPath:current.path))?.filter { folded($0) == folded(component) } ?? []
                    guard matches.count <= 1 else { throw nativeFailure("Ambiguous case spelling in file claim.") }
                    current.appendPathComponent(matches.first ?? component)
                    var s = stat()
                    if lstat(current.path,&s) == 0 {
                        guard s.st_mode & S_IFMT != S_IFLNK, s.st_mode & S_IFMT != S_IFREG || s.st_nlink == 1 else { throw nativeFailure("File claims refuse symbolic and hard links.") }
                    } else if errno != ENOENT { throw nativeFailure("Cannot validate the requested file scope.") }
                }
            }
            parts.append(part)
        }
        if let source {
            var actual = source
            for part in parts {
                let spelling = (try? FileManager.default.contentsOfDirectory(atPath:actual.path))?.first { folded($0) == folded(part) } ?? part
                actual.appendPathComponent(spelling)
            }
            try validateScopeTree(actual)
        }
        return parts.map(folded).joined(separator:"/")
    }
    /// A directory claim covers descendants too. Merely checking the directory
    /// itself would let two distinct scopes alias one file through a nested link.
    private static func validateScopeTree(_ root: URL) throws {
        var pending = [root], count = 0
        while let url = pending.popLast() {
            count += 1
            guard count <= 50_000 else { throw nativeFailure("This folder is too large to validate for links. Choose a narrower file scope.") }
            var info = stat()
            if lstat(url.path,&info) != 0 {
                if errno == ENOENT { continue }
                throw nativeFailure("Cannot validate every file in this claimed scope.")
            }
            guard info.st_mode & S_IFMT != S_IFLNK, info.st_mode & S_IFMT != S_IFREG || info.st_nlink == 1 else { throw nativeFailure("File claims refuse symbolic and hard links, including links inside claimed folders.") }
            if info.st_mode & S_IFMT == S_IFDIR {
                // Git metadata is never an assignable file scope. Other hidden
                // entries ARE inspected: a hidden alias cannot bypass exclusion.
                let children = try FileManager.default.contentsOfDirectory(at:url,includingPropertiesForKeys:nil)
                pending += children.filter { $0.lastPathComponent.lowercased() != ".git" }
            }
        }
    }
    func source(_ url: URL) async throws -> RepositoryClaimSource {
        var sourceInfo = stat()
        guard lstat(url.path,&sourceInfo) == 0, sourceInfo.st_mode & S_IFMT == S_IFDIR else { throw nativeFailure("Source claims refuse linked or missing roots.") }
        // The host validator pins a real directory and opens canonical ancestors
        // with O_NOFOLLOW. Foundation standardization alone can rewrite /private/var
        // to /var, introducing a system link that was not in the canonical path.
        let selected = try NativeScopedRoot(url), path = selected.root.path
        var gitInfo = stat()
        if lstat(URL(fileURLWithPath:path).appendingPathComponent(".git").path,&gitInfo) == 0 {
            guard gitInfo.st_mode & S_IFMT != S_IFLNK, gitInfo.st_mode & S_IFMT != S_IFREG || gitInfo.st_nlink == 1 else { throw nativeFailure("Source repository metadata cannot be linked.") }
        }
        let result = try await NativeProcess.run(executable:"/usr/bin/git",arguments:["-c","core.fsmonitor=false","rev-parse","--path-format=absolute","--git-common-dir"],directory:URL(fileURLWithPath:path),environment:["PATH":"/usr/bin:/bin","GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1","GIT_TERMINAL_PROMPT":"0"],timeoutSeconds:30,outputLimit:4096)
        guard result.exitCode == 0, !result.truncated else { throw nativeFailure("Cannot identify this source repository for file coordination.") }
        let top = try await NativeProcess.run(executable:"/usr/bin/git",arguments:["-c","core.fsmonitor=false","rev-parse","--show-toplevel"],directory:URL(fileURLWithPath:path),environment:["PATH":"/usr/bin:/bin","GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1","GIT_TERMINAL_PROMPT":"0"],timeoutSeconds:30,outputLimit:4096)
        guard top.exitCode == 0, !top.truncated else {throw nativeFailure("Cannot identify the canonical repository root.")}
        let canonical = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath:top.stdout.trimmingCharacters(in:.whitespacesAndNewlines))).path
        guard path == canonical || path.hasPrefix(canonical + "/") else {throw nativeFailure("Source is outside its repository root.")}
        var metadata = stat()
        guard lstat(canonical + "/.git",&metadata) == 0, metadata.st_mode & S_IFMT != S_IFLNK,
              metadata.st_mode & S_IFMT != S_IFREG || metadata.st_nlink == 1 else {throw nativeFailure("Source repository metadata cannot be linked.")}
        let relative = try Self.scope(path == canonical ? "" : String(path.dropFirst(canonical.count+1)),source:URL(fileURLWithPath:canonical))
        let common = try NativeTemporaryDirectory.canonical(URL(fileURLWithPath:result.stdout.trimmingCharacters(in:.whitespacesAndNewlines)))
        var s = stat(); guard stat(common.path,&s) == 0, s.st_mode & S_IFMT == S_IFDIR else { throw nativeFailure("Source repository identity is unavailable.") }
        let key = "git:\(s.st_dev):\(s.st_ino)"
        try selected.verifyRoot()
        return try transaction { state in
            // A host-registered private clone root applies to ALL its descendants,
            // including callers that encounter a descendant before the clone root.
            // Base 982d5de used Foundation's alternate path spelling as alias keys.
            let spellings = [canonical,URL(fileURLWithPath:canonical).standardizedFileURL.resolvingSymlinksInPath().path,common.path,common.standardizedFileURL.resolvingSymlinksInPath().path]
            let identities = Set(spellings.compactMap {state.aliases[$0]})
            guard identities.count <= 1 else {throw nativeFailure("Conflicting saved repository origins require host reconciliation.")}
            let identity = identities.first ?? key
            let base = spellings.compactMap {state.aliasPrefixes?[$0]}.first ?? ""
            let prefix = [base,relative].filter {!$0.isEmpty}.joined(separator:"/")
            state.aliases[canonical] = identity; state.aliases[common.path] = identity
            var prefixes = state.aliasPrefixes ?? [:];prefixes[canonical] = base;prefixes[common.path] = base;state.aliasPrefixes = prefixes
            return .init(repository:identity,root:canonical,scopeRoot:path,prefix:prefix,rootPrefix:base)
        }
    }
    func alias(_ worktree: URL, source: RepositoryClaimSource) throws {
        let path = try NativeScopedRoot(worktree).root.path
        let previousSpelling = worktree.standardizedFileURL.resolvingSymlinksInPath().path
        // NativeBuilder clones the canonical Git repository, not the selected
        // subfolder grant. Carry only the repository-root provenance prefix.
        let prefix = source.rootPrefix ?? ""
        try transaction { state in
            guard [path,previousSpelling].allSatisfy({state.aliases[$0] == nil || state.aliases[$0] == source.repository}) else { throw nativeFailure("Private workspace has conflicting repository origins.") }
            guard state.aliasPrefixes?[path] == nil || state.aliasPrefixes?[path] == prefix else {throw nativeFailure("Private workspace has conflicting source scopes.")}
            state.aliases[path] = source.repository
            var prefixes = state.aliasPrefixes ?? [:];prefixes[path] = prefix;state.aliasPrefixes = prefixes
        }
    }
    func bind(project: String, sources: [RepositoryClaimSource] = [], grants: [URL] = []) throws {
        try transaction { state in
            let roots = grants.flatMap { [try? NativeTemporaryDirectory.canonical($0).path, $0.standardizedFileURL.resolvingSymlinksInPath().path].compactMap {$0} }
            let identities = sources.map(\.repository) + state.aliases.filter { path,_ in roots.contains { path == $0 || path.hasPrefix($0 + "/") } }.map(\.value)
            var bindings = state.projectRepositories ?? [:]
            bindings[project] = Array(Set((bindings[project] ?? []) + identities)).sorted();state.projectRepositories = bindings
        }
    }
    func tasks(room: String? = nil, project: String? = nil, repositories: Set<String>? = nil) throws -> [WorkspaceTask] {
        let (visible,archives) = try transaction { state -> ([WorkspaceTask],[LegacyClaimMigration.HistoryArchive]) in
            let related = repositories ?? Set((state.projectRepositories?[project ?? ""] ?? []) + state.tasks.filter {$0.projectID == project}.compactMap(\.repositoryID))
            let visible = state.tasks.filter { task in room == nil || task.roomID == room || task.reservesPaths && (related.contains(task.repositoryID ?? "") || task.repositoryID == LegacyClaimMigration.unresolvedRepository) }
            let archives = room.map {state.legacyHistory?[$0] ?? []} ?? (state.legacyHistory ?? [:]).values.flatMap {$0}
            return (visible,archives)
        }
        var records = Dictionary(uniqueKeysWithValues:visible.map {($0.id,$0)})
        for archive in archives {
            do {for task in try LegacyClaimMigration.history(archive,root:root) {records[task.id] = task}}
            catch {
                var warning = WorkspaceTask(title:"Read-only history unavailable",folderID:"history",paths:[],owner:"Silkwire")
                warning.id = "history-warning-" + archive.digest;warning.status = "history";warning.legacyHistory = true;warning.roomID = room;warning.projectID = project
                warning.historyWarning = "Finished history could not be read. New work remains available; active recovery holds are still shown."
                records[warning.id] = warning
            }
        }
        return records.values.sorted {$0.id < $1.id}
    }
    func begin(owner: String, folder: String, title: String, paths: [String], source: RepositoryClaimSource, project: String, room: String, roomName: String, worker: String, taskID: String?) throws -> WorkspaceTask {
        guard roomAgents.contains(owner), !title.isEmpty, title.utf16.count <= 24000, paths.count <= 40 else { throw nativeFailure("Task needs a teammate, title and at most 40 relative scopes.") }
        return try transaction { state in
            try requireMigrationComplete(state)
            let scopes = Array(Set(try source.scopes(paths))).sorted()
            var task = WorkspaceTask(title:limitedUTF16(title,to:1000),folderID:folder,paths:scopes,owner:owner)
            task.canonicalScopes = true
            task.projectID = project; task.roomID = room; task.roomName = roomName; task.repositoryID = source.repository
            task.generation = UUID().uuidString; task.workers = [worker:.init(session:self.session,pid:getpid())]; task.releaseCount = 0
            if let id = taskID {
                guard let old = state.tasks.first(where:{$0.id == id.lowercased()}), old.repositoryID == source.repository,
                      old.status == "handoff", old.owner == owner, old.roomID == room,
                      scopes == old.paths else { throw nativeFailure("This handoff is not assigned to your room and teammate with this exact scope.") }
                task = old; task.status = "working"; task.nextOwner = nil; task.workspaceID = nil
                task.workers = [worker:.init(session:self.session,pid:getpid())]
            }
            if let holder = state.tasks.first(where:{$0.id != task.id && ($0.repositoryID == source.repository || $0.repositoryID == LegacyClaimMigration.unresolvedRepository) && $0.reservesPaths && WorkspaceTaskBoard.overlaps($0.paths,task.paths)}) {
                if let conflict = LegacyClaimMigration.conflictMessage(for:holder,in:state.tasks) { throw nativeFailure(conflict) }
                throw nativeFailure("Cannot start an overlapping task: \(names[holder.owner] ?? holder.owner) in room “\(holder.roomName ?? holder.roomID ?? "Unknown room")” holds \(holder.paths.map { $0.isEmpty ? "the whole source" : $0 }.joined(separator:", ")). Wait for that work to stop and finish, or ask for a handoff.")
            }
            if state.tasks.count >= 4096 { throw nativeFailure("File claim history is full; no active claims were discarded.") }
            state.tasks.removeAll {$0.id == task.id};state.tasks.append(task);return task
        }
    }
    func requireWorker(_ fence: RepositoryClaimFence) throws {
        try transaction { state in
            guard let task = state.tasks.first(where:{$0.id == fence.task && $0.generation == fence.generation}),
                  let worker = task.workers?[fence.worker], !worker.finished, !worker.uncertain,
                  !["recovery","handoff"].contains(task.status) else { throw nativeFailure("This worker no longer holds its file assignment. Nothing ran.") }
        }
    }
    /// A new explicit rebuild acquires a NEW claim when its earlier assignment
    /// ended. It never flips a finished worker/claim back to active.
    func retainJob(_ origin: RepositoryClaimFence, id: UUID) throws {
        let token = "job:" + id.uuidString.lowercased()
        try transaction { state in
            try requireMigrationComplete(state)
            guard let original = state.tasks.first(where:{$0.id == origin.task && $0.generation == origin.generation}), original.workers?[origin.worker] != nil,
                  !["recovery","handoff"].contains(original.status) else { throw nativeFailure("This workspace's assignment has changed or needs recovery. Begin a new task.") }
            func belongs(_ task: WorkspaceTask) -> Bool { (task.id == origin.task && task.generation == origin.generation || task.originTask == origin.task && task.originGeneration == origin.generation) && task.owner == original.owner && task.roomID == original.roomID }
            if let old = state.tasks.first(where:{$0.workers?[token] != nil}) {
                guard belongs(old), old.workers?[token]?.finished == false else { throw nativeFailure("A completed job cannot be replayed.") };return
            }
            var task = state.tasks.first(where:{belongs($0) && $0.reservesPaths}) ?? original
            guard !["recovery","handoff"].contains(task.status) else { throw nativeFailure("Earlier work on this assignment needs recovery.") }
            if !task.reservesPaths {
                task.id = UUID().uuidString.lowercased();task.generation = UUID().uuidString
                task.originTask = origin.task;task.originGeneration = origin.generation
                task.workers = [:];task.releaseCount = 0
            }
            if let holder = state.tasks.first(where:{$0.id != task.id && ($0.repositoryID == task.repositoryID || $0.repositoryID == LegacyClaimMigration.unresolvedRepository) && $0.reservesPaths && WorkspaceTaskBoard.overlaps($0.paths,task.paths)}) {
                throw nativeFailure("Cannot run an overlapping task: \(names[holder.owner] ?? holder.owner) in room “\(holder.roomName ?? "Unknown room")” holds these files.")
            }
            task.workers?[token] = .init(session:self.session,pid:getpid());task.status = "active"
            guard state.tasks.count < 4096 else { throw nativeFailure("File claim history is full.") }
            state.tasks.removeAll {$0.id == task.id};state.tasks.append(task)
        }
    }
    func requireJob(_ origin: RepositoryClaimFence, id: UUID) throws {
        let token = "job:" + id.uuidString.lowercased()
        let fence = try transaction { state -> RepositoryClaimFence in
            try requireMigrationComplete(state)
            guard let task = state.tasks.first(where:{ ($0.id == origin.task && $0.generation == origin.generation || $0.originTask == origin.task && $0.originGeneration == origin.generation) && $0.workers?[token] != nil }), let generation = task.generation else { throw nativeFailure("This background worker has no current file claim.") }
            return .init(task:task.id,generation:generation,worker:token)
        }
        try requireWorker(fence)
    }
    func retain(_ fence: RepositoryClaimFence, worker: String) throws {
        try transaction { state in
            try requireMigrationComplete(state)
            guard let i = state.tasks.firstIndex(where:{$0.id == fence.task && $0.generation == fence.generation}), state.tasks[i].status != "handoff", state.tasks[i].status != "recovery", state.tasks[i].workers?[fence.worker]?.finished == false else { throw nativeFailure("The workspace no longer owns this file claim; nothing ran.") }
            // A terminal worker never resurrects a claim. A new task must claim anew.
            if let holder = state.tasks.first(where:{$0.id != fence.task && ($0.repositoryID == state.tasks[i].repositoryID || $0.repositoryID == LegacyClaimMigration.unresolvedRepository) && $0.reservesPaths && WorkspaceTaskBoard.overlaps($0.paths,state.tasks[i].paths)}) { throw nativeFailure("\(names[holder.owner] ?? holder.owner) in room “\(holder.roomName ?? "Unknown room")” now holds an overlapping task.") }
            if let previous = state.tasks[i].workers?[worker] { guard !previous.finished else { throw nativeFailure("This finished worker cannot be replayed.") }; return }
            state.tasks[i].workers?[worker] = .init(session:self.session,pid:getpid()); state.tasks[i].status = "active"
        }
    }
    @discardableResult func complete(_ fence: RepositoryClaimFence, status: String, confirmed: Bool, workspace: String? = nil) throws -> Bool {
        try transaction { state in
            guard let i = state.tasks.firstIndex(where:{$0.id == fence.task && $0.generation == fence.generation}), var worker = state.tasks[i].workers?[fence.worker] else { return false }
            guard !worker.finished else { return false }
            if let workspace { state.tasks[i].workspaceID = workspace }
            if !confirmed { worker.uncertain = true;state.tasks[i].workers?[fence.worker] = worker;state.tasks[i].status = "recovery";return false }
            worker.finished = true;worker.uncertain = false;worker.outcome = status;state.tasks[i].workers?[fence.worker] = worker
            if state.tasks[i].workers!.values.allSatisfy(\.finished) {
                let outcomes = state.tasks[i].workers!.values.compactMap(\.outcome)
                state.tasks[i].status = outcomes.contains("failed") ? "failed" : outcomes.contains("stopped") ? "stopped" : "review"
                state.tasks[i].releaseCount = (state.tasks[i].releaseCount ?? 0)+1
            }
            state.tasks[i].updatedAt = Date();return true
        }
    }
    /// Only the originating teammate in its room may ask the host to verify this recovery row.
    func recoveryTask(_ id: String, owner: String, room: String) throws -> WorkspaceTask? {
        try transaction { state in
            state.tasks.first {
                $0.id == id && $0.owner == owner && $0.roomID == room
                    && $0.legacyHistory != true && $0.status == "recovery"
            }
        }
    }
    /// The host verified all outstanding workers outside the lock. A generation or worker
    /// change means the entire check has to start again.
    func closeRecovery(_ expected: WorkspaceTask) throws {
        try transaction { state in
            guard let index = state.tasks.firstIndex(where: { $0.id == expected.id }),
                  state.tasks[index].generation == expected.generation,
                  state.tasks[index].status == "recovery",
                  let workers = state.tasks[index].workers, workers == expected.workers else {
                throw nativeFailure("The recovery assignment changed during verification. Read the task board and retry.")
            }
            for (id, var worker) in workers where !worker.finished {
                worker.finished = true
                worker.uncertain = false
                worker.outcome = "released"
                state.tasks[index].workers?[id] = worker
            }
            state.tasks[index].status = "released"
            state.tasks[index].releaseCount = (state.tasks[index].releaseCount ?? 0) + 1
            state.tasks[index].updatedAt = Date()
        }
    }
    func completeJob(_ id: UUID, confirmed: Bool, status: String) throws {
        let token = "job:" + id.uuidString.lowercased()
        let fence = try transaction { state -> RepositoryClaimFence? in
            guard let task = state.tasks.first(where:{$0.workers?[token] != nil}), let generation = task.generation else { return nil }
            return .init(task:task.id,generation:generation,worker:token)
        }
        if let fence { try complete(fence,status:status,confirmed:confirmed) }
    }
    /// Silkwire closed while this job held its files, and the host has since proved that its old
    /// processes ended. The same unfinished job takes its own hold back for this session. A finished
    /// worker, another live worker, or a handed-off assignment is never revived.
    func resumeJob(_ id: UUID) throws {
        let token = "job:" + id.uuidString.lowercased()
        try transaction { state in
            try requireMigrationComplete(state)
            guard let i = state.tasks.firstIndex(where:{$0.workers?[token] != nil}), state.tasks[i].reservesPaths, state.tasks[i].legacyHistory != true, state.tasks[i].status != "handoff",
                  let workers = state.tasks[i].workers, workers[token]?.finished == false,
                  workers.allSatisfy({ $0.key == token || $0.value.finished }) else { throw nativeFailure("This job no longer holds its files. Nothing ran.") }
            state.tasks[i].workers?[token] = .init(session:self.session,pid:getpid());state.tasks[i].status = "active"
        }
    }
    func stoppingJob(_ id: UUID) throws {
        let token = "job:" + id.uuidString.lowercased()
        try transaction { state in
            if let i = state.tasks.firstIndex(where:{$0.workers?[token]?.finished == false}), state.tasks[i].status != "recovery" { state.tasks[i].status = "stopping" }
        }
    }
    func observe(_ fence: RepositoryClaimFence, status: String, workspace: String?) throws {
        try transaction { state in
            guard let i = state.tasks.firstIndex(where:{$0.id == fence.task && $0.generation == fence.generation}), state.tasks[i].workers?[fence.worker]?.finished == false else { return }
            if let workspace { state.tasks[i].workspaceID = workspace }
            if !["recovery","handoff"].contains(state.tasks[i].status) { state.tasks[i].status = status == "stopping" ? "stopping" : "active" }
        }
    }
    func handoff(_ id: String, owner: String, room: String, to: String, toRoom: String? = nil, toRoomName: String? = nil) throws -> WorkspaceTask {
        try transaction { state in
            try requireMigrationComplete(state)
            guard agents.contains(to), let i = state.tasks.firstIndex(where:{$0.id == id.lowercased() && $0.owner == owner && $0.roomID == room}),
                  state.tasks[i].legacyHistory != true, (state.tasks[i].workers ?? [:]).values.allSatisfy(\.finished), state.tasks[i].status != "recovery", state.tasks[i].status != "handoff" else { throw nativeFailure("Wait until this room's worker can no longer write before handing off its task.") }
            guard !state.tasks.contains(where:{$0.id != id.lowercased() && ($0.repositoryID == state.tasks[i].repositoryID || $0.repositoryID == LegacyClaimMigration.unresolvedRepository) && $0.reservesPaths && WorkspaceTaskBoard.overlaps($0.paths,state.tasks[i].paths)}) else { throw nativeFailure("Another room now holds an overlapping task; no handoff was made.") }
            state.tasks[i].generation = UUID().uuidString;state.tasks[i].owner = to;state.tasks[i].nextOwner = to;state.tasks[i].roomID = toRoom ?? room;state.tasks[i].roomName = toRoomName ?? state.tasks[i].roomName
            state.tasks[i].workers = [:];state.tasks[i].status = "handoff";state.tasks[i].releaseCount = 0;return state.tasks[i]
        }
    }
}
