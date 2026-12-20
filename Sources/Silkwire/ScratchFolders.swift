import Foundation
import Darwin

/// One scratch folder Silkwire made, as it was the moment it was made.
struct ScratchFolder: Codable, Equatable {
    var id: String
    var agent: String
    var conversationID: String
    var path: String
    /// The folder's identity on disk. A folder at the same path with another identity isn't it.
    var device: Int64
    var inode: UInt64
    var createdAt: Date
}

/// COMPUTER scratch: private folders for a teammate's current job in one room.
///
/// - Only folders in Silkwire's own record are ever cleared, matched to the folder on disk by its
///   identity. No path or name from a teammate is used.
/// - Clearing works through open folder handles, one level at a time, and never follows a link: a
///   link inside is removed, what it points to isn't touched. A swapped folder is refused untouched.
/// - Folders live in this Mac user's private temporary folder, which macOS also tidies. The record is
///   in the library's Computer Control folder, so leftovers are found again after a restart.
final class ScratchFolders: @unchecked Sendable {
    struct Failure: LocalizedError { let errorDescription: String?; init(_ text: String) { errorDescription = text } }
    static let limitPerJob = 12
    private let file: URL
    private let parent: String
    private let lock = NSLock()
    private var saved: [ScratchFolder]
    /// Tests stand in for the process scan.
    var inUse: (String) -> Bool = ScratchFolders.processesUse

    init(record: URL, parent: URL = SilkwireTemporary.directory) {
        file = record
        let place = SafeDatabaseRead.real(parent.path) ?? parent.path
        self.parent = place
        // A record edited by hand can only ever name folders Silkwire itself could have made.
        saved = ((try? JSONDecoder().decode([ScratchFolder].self, from: Data(contentsOf: record))) ?? []).filter { UUID(uuidString: $0.id) != nil && $0.path == Self.path(place, $0.id) }
    }
    private static func path(_ parent: String, _ id: String) -> String { parent + "/silkwire-scratch-" + id }
    var folders: [ScratchFolder] { lock.lock(); defer { lock.unlock() }; return saved }
    private func change(_ edit: (inout [ScratchFolder]) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var next = saved; edit(&next)
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        saved = next
    }

    func make(agent: String, conversationID: String, now: Date = Date()) throws -> ScratchFolder {
        let mine = folders.filter { $0.agent == agent && $0.conversationID == conversationID }
        guard mine.count < Self.limitPerJob else { throw Failure("This job already has \(mine.count) scratch folders. Clear them first.") }
        let id = UUID().uuidString.lowercased()
        let path = Self.path(parent, id)
        guard mkdir(path, 0o700) == 0 else { throw Failure("Silkwire couldn't make a scratch folder (\(String(cString: strerror(errno)))).") }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw Failure("Silkwire couldn't make a scratch folder.") }
        let folder = ScratchFolder(id: id, agent: agent, conversationID: conversationID, path: path, device: Int64(info.st_dev), inode: UInt64(info.st_ino), createdAt: now)
        // A folder Silkwire can't record is one it could never clear, so it isn't handed out.
        do { try change { $0.append(folder) } } catch { rmdir(path); throw Failure("Silkwire couldn't record the scratch folder, so it wasn't made (\(error.localizedDescription)).") }
        return folder
    }
    /// The real folders this teammate may read databases in, in this room: recorded and still themselves.
    func roots(agent: String, conversationID: String) -> [String] {
        folders.filter { $0.agent == agent && $0.conversationID == conversationID }.filter { folder in
            guard let fd = Self.openItself(folder) else { return false }
            close(fd); return true
        }.map(\.path)
    }

    struct Cleared { var removed = 0; var kept: [String] = []; var stopped = false }
    /// Clears this teammate's folders for this room, and no others.
    func clear(agent: String, conversationID: String, stop: SafeActionStop) -> Cleared {
        clear(folders.filter { $0.agent == agent && $0.conversationID == conversationID }, stop: stop)
    }
    /// Clears folders whose job is over (`finished`), unless something still has them open.
    @discardableResult func sweep(finished: Set<String>) -> Cleared {
        clear(folders.filter { finished.contains($0.id) }, stop: SafeActionStop())
    }
    private func clear(_ chosen: [ScratchFolder], stop: SafeActionStop) -> Cleared {
        var result = Cleared()
        for folder in chosen {
            if stop.stopped { result.stopped = true; return result }
            let name = (folder.path as NSString).lastPathComponent
            var info = stat()
            if lstat(folder.path, &info) != 0, errno == ENOENT {
                // Already gone (macOS tidied it, or the shell did): only the record is left.
                try? change { $0.removeAll { $0.id == folder.id } }; result.removed += 1; continue
            }
            guard let fd = Self.openItself(folder) else { result.kept.append("\(name): it isn't the folder Silkwire made any more, so it was left alone."); continue }
            defer { close(fd) }
            if inUse(folder.path) { result.kept.append("\(name): something is still running in it or has a file open there."); continue }
            do {
                try Self.empty(fd, device: dev_t(folder.device), stop: stop, depth: 0)
                let up = open((folder.path as NSString).deletingLastPathComponent, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
                guard up >= 0 else { throw Failure("its place on disk changed.") }
                defer { close(up) }
                var now = stat()
                guard fstatat(up, name, &now, AT_SYMLINK_NOFOLLOW) == 0, UInt64(now.st_ino) == folder.inode, Int64(now.st_dev) == folder.device else { throw Failure("it was swapped for something else.") }
                guard unlinkat(up, name, AT_REMOVEDIR) == 0 else { throw Failure(String(cString: strerror(errno))) }
                try? change { $0.removeAll { $0.id == folder.id } }
                result.removed += 1
            } catch is CancellationError { result.stopped = true; return result }
            catch { result.kept.append("\(name): \(error.localizedDescription)") }
        }
        return result
    }

    /// The folder itself, by its record and its identity, never through a link.
    private static func openItself(_ folder: ScratchFolder) -> Int32? {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, UInt64(info.st_ino) == folder.inode, Int64(info.st_dev) == folder.device, info.st_uid == getuid() else { close(fd); return nil }
        return fd
    }
    /// Removes everything in an open folder. Links are removed, never followed; another disk mounted
    /// inside is never entered.
    private static func empty(_ fd: Int32, device: dev_t, stop: SafeActionStop, depth: Int) throws {
        guard depth < 200 else { throw Failure("its folders go too deep.") }
        _ = fchmod(fd, 0o700)
        // Names are read first: removing entries while reading a folder can skip some.
        let reading = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard reading >= 0 else { throw Failure(String(cString: strerror(errno))) }
        guard let stream = fdopendir(reading) else { close(reading); throw Failure(String(cString: strerror(errno))) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) } }
            if name != ".", name != ".." { names.append(name) }
        }
        closedir(stream)
        for name in names {
            if stop.stopped { throw CancellationError() }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { if errno == ENOENT { continue }; throw Failure("\(name): " + String(cString: strerror(errno))) }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                guard unlinkat(fd, name, 0) == 0 || errno == ENOENT else { throw Failure("\(name): " + String(cString: strerror(errno))) }
                continue
            }
            guard info.st_dev == device else { throw Failure("\(name) is another disk, so it was left alone.") }
            // A folder the teammate made unreadable is still inside its own scratch folder.
            if info.st_mode & 0o700 != 0o700 { _ = fchmodat(fd, name, 0o700, AT_SYMLINK_NOFOLLOW) }
            let inner = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard inner >= 0 else { throw Failure("\(name): " + String(cString: strerror(errno))) }
            defer { close(inner) }
            var opened = stat()
            guard fstat(inner, &opened) == 0, opened.st_ino == info.st_ino, opened.st_dev == device else { throw Failure("\(name) changed while it was being cleared.") }
            try empty(inner, device: device, stop: stop, depth: depth + 1)
            guard unlinkat(fd, name, AT_REMOVEDIR) == 0 || errno == ENOENT else { throw Failure("\(name): " + String(cString: strerror(errno))) }
        }
    }

    /// Whether any other process of this user works in the folder: its current folder, its program,
    /// or a file it has open.
    static func processesUse(_ folder: String) -> Bool {
        func inside(_ path: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }
        func text<T>(_ value: T) -> String { withUnsafeBytes(of: value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 256)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        for pid in pids.prefix(max(0, Int(count))) where pid > 0 && pid != getpid() {
            var places = proc_vnodepathinfo()
            let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
            // Another user's process can't be read, and can't be in a folder only this user may enter.
            guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &places, size) == size else { continue }
            if inside(text(places.pvi_cdir.vip_path)) { return true }
            var program = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            if proc_pidpath(pid, &program, UInt32(program.count)) > 0, inside(String(cString: program)) { return true }
            let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard needed > 0 else { continue }
            var open = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / MemoryLayout<proc_fdinfo>.stride + 16)
            let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &open, Int32(open.count * MemoryLayout<proc_fdinfo>.stride))
            for item in open.prefix(max(0, Int(filled)) / MemoryLayout<proc_fdinfo>.stride) where item.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var vnode = vnode_fdinfowithpath()
                let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                if proc_pidfdinfo(pid, item.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, size) == size, inside(text(vnode.pvip.vip_path)) { return true }
            }
        }
        return false
    }
}
