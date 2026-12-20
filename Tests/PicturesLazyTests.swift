import Foundation
import AppKit
import ImageIO

// pictures-lazy-1: pictures stay on disk in the SQLite library's Media and load only when shown.
// Proves nothing is lost: every picture reloads by reference, reads back byte-identical, exports,
// is sent to teammates byte-identical, and works in drafts and queued additions; saving never
// rewrites, moves or removes a Media file; the thumbnail cache is capped by memory, does not
// thrash, and never decodes more than two pictures at once. Synthetic libraries and a synthetic
// transport only.
@MainActor final class PictureTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    var received: [[Data]] = []
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: "fixture-" + agent, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        received.append(attachments.map(\.data))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(10))
            self?.eventHandler?(.delta("Seen."))
            self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct PicturesLazyTests {
    static var failures = 0, passes = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { passes += 1; print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    static func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<1500 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Timed out: " + label)
    }

    /// A deterministic PNG of the given size with a noisy area (so files are distinct and large).
    static func png(_ width: Int, _ height: Int, seed: UInt64) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        var state = seed &* 6364136223846793005 &+ 1442695040888963407
        let pixels = rep.bitmapData!
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * rep.bytesPerRow) + x * 4
                if x < width / 3 && y < height / 2 {
                    state = state &* 6364136223846793005 &+ 1442695040888963407
                    pixels[i] = UInt8(truncatingIfNeeded: state >> 33); pixels[i + 1] = UInt8(truncatingIfNeeded: state >> 41); pixels[i + 2] = UInt8(truncatingIfNeeded: state >> 49)
                } else { pixels[i] = UInt8(x % 251); pixels[i + 1] = UInt8(y % 241); pixels[i + 2] = UInt8(truncatingIfNeeded: seed) }
                pixels[i + 3] = 255
            }
        }
        return rep.representation(using: .png, properties: [:])!
    }
    static func pixelSize(_ data: Data) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return nil }
        return (w, h)
    }
    /// Every file under Media: path -> (size, sha256, mtime, inode). Equal manifests mean no file
    /// was written, replaced, moved or removed.
    static func manifest(_ media: URL) throws -> [String: String] {
        var out: [String: String] = [:]
        guard let walk = FileManager.default.enumerator(at: media, includingPropertiesForKeys: nil) else { return out }
        for case let url as URL in walk {
            var info = stat(); guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let data = try Data(contentsOf: url)
            out[url.path.replacingOccurrences(of: media.path, with: "")] = "\(info.st_size) \(FolderMedia.digest(data)) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) \(info.st_ino)"
        }
        return out
    }
    static func crc32(_ bytes: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1))) }
        }
        return ~crc
    }
    /// `png` grown to exactly `size` bytes with a valid tEXt chunk before IEND (still a valid PNG,
    /// same pixels). nil when `png` is already too large to pad.
    static func padded(_ png: Data, to size: Int) -> Data? {
        let extra = size - png.count
        guard extra >= 12 + 2 else { return nil }
        var chunk = Data("tEXt".utf8)
        chunk.append(Data("Comment".utf8)); chunk.append(0)
        chunk.append(Data(repeating: UInt8(ascii: "x"), count: extra - 12 - 8))
        var out = png.prefix(png.count - 12)
        withUnsafeBytes(of: UInt32(chunk.count - 4).bigEndian) { out.append(contentsOf: $0) }
        out.append(chunk)
        withUnsafeBytes(of: crc32(chunk).bigEndian) { out.append(contentsOf: $0) }
        out.append(png.suffix(12))
        return Data(out)
    }
    static func allAttachments(_ rooms: [Conversation]) -> [Attachment] {
        rooms.flatMap { $0.draftAttachments + ($0.queuedAttachments ?? []) + $0.messages.flatMap { $0.attachments ?? [] } }
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PicturesLazyTests-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }

        // Synthetic pictures: ordinary screenshots, one very large one, one used twice, a text file.
        let shots = (0..<6).map { png(1280 + $0 * 40, 800, seed: UInt64($0 + 1)) }
        let large = png(5120, 2880, seed: 99)
        let draftShot = png(900, 600, seed: 7), queuedShot = png(700, 500, seed: 8)
        let textFile = Data("plain text attachment".utf8)
        var originals: [UUID: Data] = [:]
        func attachment(_ data: Data, _ name: String, _ mime: String = "image/png") -> Attachment {
            let a = Attachment(name: name, mimeType: mime, data: data); originals[a.id] = data; return a
        }
        var project = Project(); project.name = "Pictures fixture"; project.participants = ["claude"]
        var room = Conversation(); room.projectID = project.id; room.title = "Picture room"; room.conversationRounds = 1
        for (i, shot) in shots.enumerated() {
            room.messages.append(Message(author: "Jason", text: "Shot \(i)", state: "sent", attachments: [attachment(shot, "Shot \(i).png")]))
            room.messages.append(Message(author: "Claude", text: "Reply \(i)", state: "completed"))
        }
        room.messages.append(Message(author: "Jason", text: "Large", state: "sent", attachments: [attachment(large, "Large.png"), attachment(textFile, "notes.txt", "text/plain")]))
        room.messages.append(Message(author: "Jason", text: "Same picture again", state: "sent", attachments: [attachment(shots[0], "Shot 0 again.png")]))
        room.draftAttachments = [attachment(draftShot, "Draft.png")]
        room.queuedText = "Queued words"; room.queuedAttachments = [attachment(queuedShot, "Queued.png")]
        var archived = Conversation(); archived.projectID = project.id; archived.title = "Picture room · earlier"; archived.archived = true
        archived.messages = [Message(author: "Jason", text: "Old shot", state: "sent", attachments: [attachment(shots[5], "Old.png")])]
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, archived], projects: [project]); workspace.environment = "staging"
        let root = base.appendingPathComponent("Library", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let mediaURL = LibraryLayout.singleMedia(root.appendingPathComponent("SQLite Library", isDirectory: true)).directory

        // 1. First SQLite launch imports; the store then holds every picture by reference.
        do {
            let store = ConversationStore(directory: root, environment: environment, workspaceSandbox: environment, sqlite: true)
            check(store.storageError == nil && store.savesToSQLite, "first launch imports the picture library into SQLite")
            check(mediaURL.path == store.sqliteRoot.appendingPathComponent("Media").path, "fixture reads the store's own Media folder")
            let held = allAttachments(store.conversations.map { $0.id == store.conversation.id ? store.conversation : $0 })
            check(held.count == originals.count && held.allSatisfy(\.isStored), "after the import every attachment is held as a Media reference (\(held.filter(\.isStored).count)/\(originals.count))")
        }
        let mediaBefore = try manifest(mediaURL)
        check(mediaBefore.count == 10, "Media holds each distinct attachment once (10 files for 12 attachments)")

        // 2. Relaunch: nothing is read into memory; every byte reads back identical on demand.
        var roomID = UUID()
        do {
            let store = ConversationStore(directory: root, environment: environment, workspaceSandbox: environment, sqlite: true)
            check(store.storageError == nil && store.savesToSQLite, "relaunch opens the SQLite library")
            let rooms = store.conversations.map { $0.id == store.conversation.id ? store.conversation : $0 }
            roomID = store.conversation.id
            let held = allAttachments(rooms)
            check(held.count == originals.count && held.allSatisfy(\.isStored), "relaunch holds every attachment (messages, archived, draft, queued) by reference, no bytes")
            check(held.allSatisfy { a in originals[a.id].map { a.byteCount == $0.count } == true }, "sizes are known without reading any file")
            check(held.allSatisfy { (try? $0.readData()) == originals[$0.id] }, "every attachment reads back byte-identical")
            check(held.allSatisfy { $0.data == originals[$0.id] }, "the data property returns the same bytes")
            check(held.first { $0.name == "notes.txt" }?.text == "plain text attachment", "text attachments read their text")
            check(store.conversation.draftAttachments.map(\.name) == ["Draft.png"] && store.conversation.queuedAttachments?.map(\.name) == ["Queued.png"], "draft and queued pictures come back in place")

            // 3. Exports keep complete bytes: portable JSON, the database's own export, a Project export.
            let encoded = try JSONEncoder().encode(ConversationWorkspace(activeID: store.conversation.id, conversations: rooms, projects: store.projects))
            let portable = try JSONDecoder().decode(ConversationWorkspace.self, from: encoded)
            check(allAttachments(portable.conversations).allSatisfy { !$0.isStored && $0.data == originals[$0.id] }, "portable JSON export carries every picture's complete bytes")
            check(!String(decoding: encoded, as: UTF8.self).contains("mediaSHA256"), "portable JSON holds no Media references")
            let exported = try LibraryDatabase(url: LibraryLayout.singleDatabaseURL(store.sqliteRoot)).exportWorkspace(media: LibraryLayout.singleMedia(store.sqliteRoot))
            let exportedBytes = (exported["conversations"] as? [[String: Any]] ?? []).flatMap { ($0["messages"] as? [[String: Any]] ?? []).flatMap { $0["attachments"] as? [[String: Any]] ?? [] } }
                .compactMap { a -> (String, Data)? in (a["data"] as? String).flatMap { Data(base64Encoded: $0) }.map { (a["id"] as? String ?? "", $0) } }
            check(exportedBytes.count == 10 && exportedBytes.allSatisfy { UUID(uuidString: $0.0).flatMap { originals[$0] } == $0.1 }, "database export reads every message picture byte-identical")
            let split = base.appendingPathComponent("split"), project = base.appendingPathComponent("project-export")
            _ = try LibraryLayout.importLibrary(encoded, into: split)
            try LibraryLayout.exportProject(store.projects[0].id.uuidString, from: split, to: project)
            let projectWorkspace = try LibraryDatabase(url: project.appendingPathComponent("Library.sqlite")).exportWorkspace(media: FolderMedia(directory: project.appendingPathComponent("Media")))
            let projectData = try JSONSerialization.data(withJSONObject: projectWorkspace["conversations"] ?? [])
            let projectRooms = try JSONDecoder().decode([Conversation].self, from: projectData)
            check(allAttachments(projectRooms).count == originals.count && allAttachments(projectRooms).allSatisfy { $0.data == originals[$0.id] }, "Project export copies every picture, draft and queued one included, byte-identical")

            // 4. Thumbnails and full resolution, straight from the files.
            let loader = PictureLoader(budget: 32 * 1024 * 1024, concurrent: 2)
            let largeRef = held.first { $0.name == "Large.png" }!
            let thumb = await loader.thumbnail(largeRef, width: 56, height: 44)
            check(thumb != nil && max(thumb!.width, thumb!.height) <= 160 && min(thumb!.width, thumb!.height) >= 88, "a chat thumbnail of a 5120×2880 picture is small (\(thumb.map { "\($0.width)×\($0.height)" } ?? "none"))")
            let full = await loader.full(largeRef)
            check(full?.width == 5120 && full?.height == 2880, "opening a picture decodes it at full resolution")
            check(largeRef.bytes.fileURL.map { files.fileExists(atPath: $0.path) } == true, "thumbnails read the stored file itself")

            // 5. Saving after relaunch: new message, edited draft text, room switch. Media unchanged.
            store.conversation.draft = "Edited draft text"
            store.conversation.messages.append(Message(author: "Claude", text: "A new reply", state: "completed"))
            check(store.save(), "saving a library held by reference succeeds")
            check(try manifest(mediaURL) == mediaBefore, "saving never writes, moves or removes a Media file")
        }

        // 6. Relaunch again: everything still there and identical.
        do {
            let store = ConversationStore(directory: root, environment: environment, workspaceSandbox: environment, sqlite: true)
            let held = allAttachments(store.conversations.map { $0.id == store.conversation.id ? store.conversation : $0 })
            check(store.storageError == nil && held.count == originals.count && held.allSatisfy { $0.isStored && $0.data == originals[$0.id] }, "after saving and relaunching every picture is still identical")
            check(store.conversation.draft == "Edited draft text" && store.conversation.draftAttachments.first?.data == draftShot, "the draft keeps its picture across saves")
        }

        // 7. Sending: the queued picture, the draft picture from before the relaunch and a new one
        // reach the teammate byte-identical, in order.
        func started(_ directory: URL, _ env: WorkspaceEnvironment) async throws -> (ConversationStore, () -> PictureTransport?) {
            var made: [String: PictureTransport] = [:]
            let store = ConversationStore(directory: directory, transportFactory: { agent, _ in let t = PictureTransport(agent); made[agent] = t; return t },
                                          environment: env, workspaceSandbox: env, sqlite: true)
            store.completionHandler = { _ in }; store.builderCompletionHandler = {}
            await store.start()
            try await wait("connected") { !store.connecting && store.seats["claude"]?.state == "connected" }
            return (store, { made["claude"] })
        }
        do {
            let (store, claude) = try await started(root, environment)
            check(store.conversation.id == roomID, "the picture room is open")
            // A saved addition returns to the composer after a restart (the app may already have done it).
            if store.hasQueued { store.unqueue() }
            check(Set(store.conversation.draftAttachments.map(\.name)) == ["Queued.png", "Draft.png"] && store.conversation.draftAttachments.allSatisfy(\.isStored), "the queued and draft pictures are in the composer, by reference")
            let fresh = png(1024, 640, seed: 42)
            let added = Attachment(name: "Pasted image.png", mimeType: "image/png", data: fresh)
            originals[added.id] = fresh
            try store.addAttachment(added)
            try await wait("new picture stored") { store.conversation.draftAttachments.last?.isStored == true }
            check(store.conversation.draftAttachments.last?.id == added.id && store.conversation.draftAttachments.last?.data == fresh, "a new picture is stored in Media and then held by reference, same id and bytes")
            let now = try manifest(mediaURL)
            check(now.filter { mediaBefore[$0.key] == nil }.count == 1 && mediaBefore.allSatisfy { now[$0.key] == $0.value }, "storing a new picture adds one file and leaves every other Media file untouched")
            let expected = store.conversation.draftAttachments.map { originals[$0.id]! }
            store.conversation.draft = "Three pictures"
            store.send()
            try await wait("sent") { !store.busy && claude()?.received.count == 1 }
            check(claude()?.received.first == expected && expected.count == 3, "Send delivers the queued, draft and new pictures byte-identical, in order")
            let sent = store.conversation.messages.last { $0.author == "Jason" }
            check(sent?.attachments?.allSatisfy(\.isStored) == true && sent?.attachments?.map(\.data) == expected, "the sent message keeps its pictures by reference")
            check(store.save(), "the sent message saves")
            let after = try manifest(mediaURL)
            check(mediaBefore.allSatisfy { after[$0.key] == $0.value }, "after sending and saving, every original Media file is unchanged")
        }

        // 8. A damaged copy (synthetic library only): unreadable bytes are never sent.
        do {
            let damaged = base.appendingPathComponent("Damaged", isDirectory: true)
            try files.copyItem(at: root, to: damaged)
            let env2 = WorkspaceEnvironment(staging: true, library: damaged)
            let (store, claude) = try await started(damaged, env2)
            check(store.storageError == nil, "the copied library opens")
            let target = store.conversation.messages.compactMap { $0.attachments?.first }.first { $0.name == "Shot 1.png" }!
            let file = target.bytes.fileURL!
            check(file.path.hasPrefix(damaged.path), "the damaged file is in the copy, not the fixture library")
            var flipped = try Data(contentsOf: file); flipped[flipped.count / 2] ^= 0xFF
            try flipped.write(to: file)
            check((try? target.readData()) == nil && target.data.isEmpty, "a same-size damaged file is refused when read, never returned as different bytes")
            store.conversation.draftAttachments = [target]
            store.conversation.draft = "Send the damaged one"
            store.send()
            check(store.conversation.draft == "Send the damaged one" && store.conversation.draftAttachments.map(\.id) == [target.id] && store.status.contains("can't be read"), "Send refuses a damaged picture, keeps the draft and says why (\(store.status))")
            check(claude()?.received.isEmpty == true, "nothing reached the teammate")
            let wrongSize = store.conversation.messages.compactMap { $0.attachments?.first }.first { $0.name == "Shot 2.png" }!
            try Data("short".utf8).write(to: wrongSize.bytes.fileURL!)
            let reopened = ConversationStore(directory: damaged, environment: env2, workspaceSandbox: env2, sqlite: true)
            check(reopened.storageError != nil, "a missing or wrong-size picture still stops the library opening, as before")
        }

        // 8b. A different, valid PNG of the same size in place of a stored picture (synthetic copy
        // only). Opening checks the bytes it decodes against the picture's fingerprint, so it
        // refuses the swap; every intact picture still opens at its original resolution; opening
        // never changes a Media file.
        do {
            let fixtureBefore = try manifest(mediaURL)
            let swapped = base.appendingPathComponent("Swapped", isDirectory: true)
            try files.copyItem(at: root, to: swapped)
            let env4 = WorkspaceEnvironment(staging: true, library: swapped)
            let store = ConversationStore(directory: swapped, environment: env4, workspaceSandbox: env4, sqlite: true)
            check(store.storageError == nil, "the swap copy opens")
            let rooms = store.conversations.map { $0.id == store.conversation.id ? store.conversation : $0 }
            let held = allAttachments(rooms)
            let target = held.first { $0.name == "Shot 3.png" }!
            let original = originals[target.id]!
            let file = target.bytes.fileURL!
            check(file.path.hasPrefix(swapped.path), "the swapped file is in the copy, not the fixture library")
            let substitute = padded(png(320, 200, seed: 77), to: original.count)!
            check(substitute.count == original.count && FolderMedia.digest(substitute) != target.bytes.sha256 && pixelSize(substitute).map { $0 == (320, 200) } == true,
                  "the substitute is a different, valid 320×200 PNG of exactly the same file size (\(substitute.count) bytes)")
            try substitute.write(to: file)
            let swappedMedia = file.deletingLastPathComponent().deletingLastPathComponent()
            let copyBefore = try manifest(swappedMedia)
            let fileDecodes = CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            check(fileDecodes?.width == 320 && fileDecodes?.height == 200, "the swapped file would decode as a picture if read without its fingerprint (\(fileDecodes.map { "\($0.width)×\($0.height)" } ?? "none"))")
            let loader = PictureLoader(budget: 32 * 1024 * 1024, concurrent: 2)
            let opened = await loader.full(target)
            check(opened == nil, "opening refuses a same-size picture whose bytes don't match its fingerprint (\(opened.map { "\($0.width)×\($0.height) shown" } ?? "refused"))")
            check(PictureLoader.decodeFull(target) == nil, "the full-size decode itself refuses the mismatch")
            check((try? target.readData()) == nil, "reading its bytes refuses the mismatch too")
            var intact = 0, intactOK = 0, seen = Set<UUID>(), names: [String] = []
            for a in held where a.isImage && originals[a.id] != nil && a.bytes.sha256 != target.bytes.sha256 && seen.insert(a.id).inserted {
                intact += 1; names.append(a.name)
                let image = await loader.full(a)
                if let image, let size = pixelSize(originals[a.id]!), image.width == size.0, image.height == size.1 { intactOK += 1 }
            }
            check(intact == 11 && intactOK == intact, "every intact picture still opens at its original resolution (\(intactOK)/\(intact): \(names.sorted().joined(separator: ", ")))")
            check(try manifest(swappedMedia) == copyBefore, "opening pictures changes no Media file in the copy (the substitute is left as found)")
            check(try manifest(mediaURL) == fixtureBefore && (try? Data(contentsOf: mediaURL.appendingPathComponent(String(target.bytes.sha256.prefix(2))).appendingPathComponent(target.bytes.sha256))) == original,
                  "the fixture library's Media is unchanged and still holds the original picture")
        }

        // 9. workspace.json libraries are unchanged: pictures stay as bytes, nothing is externalized.
        do {
            let jsonRoot = base.appendingPathComponent("JSONLibrary", isDirectory: true)
            try files.createDirectory(at: jsonRoot, withIntermediateDirectories: true)
            try JSONEncoder().encode(workspace).write(to: jsonRoot.appendingPathComponent("workspace.json"))
            let env3 = WorkspaceEnvironment(staging: true, library: jsonRoot)
            let store = ConversationStore(directory: jsonRoot, environment: env3, workspaceSandbox: env3, sqlite: false)
            check(!store.savesToSQLite && store.pictureMedia == nil, "a workspace.json library has no picture store")
            try store.addAttachment(Attachment(name: "p.png", mimeType: "image/png", data: shots[1]))
            try await Task.sleep(for: .milliseconds(200))
            check(allAttachments([store.conversation]).allSatisfy { !$0.isStored }, "workspace.json libraries keep pictures as bytes, as before")
        }

        // 10. The thumbnail cache: capped by memory, least recently used out, no thrash, two at a time.
        do {
            let pictureRoot = base.appendingPathComponent("Cache", isDirectory: true)
            let media = FolderMedia(directory: pictureRoot)
            try files.createDirectory(at: pictureRoot, withIntermediateDirectories: true)
            let pictures = (0..<24).map { i -> Attachment in
                let data = png(800 + i * 8, 500, seed: UInt64(200 + i))
                return Attachment(id: UUID(), name: "\(i).png", mimeType: "image/png", storedSHA256: try! media.store(data), byteCount: data.count, media: media)
            }
            // Each 56×44 thumbnail is about 141×88 px × 4 bytes ≈ 50 KB.
            let small = PictureLoader(budget: 400 * 1024, concurrent: 2)
            for p in pictures { _ = await small.thumbnail(p, width: 56, height: 44) }
            check(small.usedBytes <= 400 * 1024 && small.stats.evictions > 0, "the cache never holds more than its memory cap (\(small.usedBytes) of \(400 * 1024) bytes, \(small.cachedCount) thumbnails)")
            let last = pictures.suffix(3)
            let decodes = small.stats.decodes
            for p in last { _ = await small.thumbnail(p, width: 56, height: 44) }
            check(small.stats.decodes == decodes, "the most recently shown thumbnails are still cached (least recently used go first)")
            let roomy = PictureLoader(budget: 32 * 1024 * 1024, concurrent: 2)
            for _ in 0..<3 { for p in pictures { _ = await roomy.thumbnail(p, width: 56, height: 44) } }
            check(roomy.stats.decodes == pictures.count && roomy.stats.evictions == 0, "scrolling the same pictures three times decodes each once (\(roomy.stats.decodes) decodes, \(roomy.stats.hits) hits)")
            check(PictureLoader.thumbnailBudget == 32 * 1024 * 1024 && PictureLoader.concurrentDecodes == 2, "the app's cap is 32 MB of decoded thumbnails, two decodes at once")
            // A fling: 24 requests at once; half are cancelled (scrolled away) while waiting.
            let gated = PictureLoader(budget: 32 * 1024 * 1024, concurrent: 2)
            let tasks = pictures.map { p in Task { await gated.thumbnail(p, width: 56, height: 44) } }
            for (i, task) in tasks.enumerated() where i % 2 == 1 { task.cancel() }
            var finished = 0
            for task in tasks { if await task.value != nil { finished += 1 } }
            check(gated.stats.peakConcurrent <= 2, "never more than two pictures decode at once (peak \(gated.stats.peakConcurrent))")
            check(gated.stats.cancelled > 0 && gated.stats.decodes < pictures.count, "pictures scrolled away before their turn are never decoded (\(gated.stats.cancelled) cancelled, \(gated.stats.decodes) decoded)")
            check(finished >= pictures.count / 2, "every picture still on screen gets its thumbnail (\(finished))")
        }

        print("\(passes) passed, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
