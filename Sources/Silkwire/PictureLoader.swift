import Foundation
import AppKit
import ImageIO

/// pictures-lazy-1: what the chat shows of a picture, loaded only while it is shown.
///
/// - Thumbnails are decoded straight from the picture's file in the library's Media store
///   (ImageIO, never the whole file in memory as Data), at the size the chat draws them.
/// - They are kept in one cache capped by the memory the decoded images use
///   (`thumbnailBudget`, 32 MB), least recently used first out. One room's pictures are far
///   below the cap, so scrolling a room back and forth reuses what is cached instead of
///   decoding again; evicting removes only the oldest entries down to 90% of the cap.
/// - At most `concurrentDecodes` (2) pictures are decoded at once. A request whose view has
///   gone (fast scrolling) is cancelled while it waits, so a long fling through
///   picture-heavy rooms never queues up hundreds of decodes or their memory.
/// - Full resolution is decoded only when a picture is opened, and is not cached.
/// Nothing here writes, moves or changes a picture file.
final class PictureLoader: @unchecked Sendable {
    static let shared = PictureLoader()
    static let thumbnailBudget = 32 * 1024 * 1024
    static let concurrentDecodes = 2

    /// One thumbnail per picture and drawn size.
    struct Key: Hashable { var id: UUID; var sha: String; var width: Int; var height: Int; var fill: Bool
        init(_ attachment: Attachment, width: CGFloat, height: CGFloat, fill: Bool) {
            id = attachment.id; sha = attachment.bytes.sha256; self.width = Int(width); self.height = Int(height); self.fill = fill
        } }
    private final class Entry { let image: CGImage; let cost: Int; var tick: UInt64
        init(image: CGImage, cost: Int, tick: UInt64) { self.image = image; self.cost = cost; self.tick = tick } }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var used = 0, tick: UInt64 = 0
    let budget: Int
    private let gate: DecodeGate
    /// Measurements for tests and the agent-test status: decodes done, cache hits, evictions,
    /// the highest number decoding at once, and requests cancelled while waiting.
    private var counts = Stats()
    var stats: Stats { lock.lock(); defer { lock.unlock() }; return counts }
    struct Stats: Equatable { var decodes = 0, hits = 0, evictions = 0, peakConcurrent = 0, cancelled = 0, failures = 0 }

    init(budget: Int = PictureLoader.thumbnailBudget, concurrent: Int = PictureLoader.concurrentDecodes) {
        self.budget = budget; gate = DecodeGate(limit: concurrent)
    }

    var usedBytes: Int { lock.lock(); defer { lock.unlock() }; return used }
    var cachedCount: Int { lock.lock(); defer { lock.unlock() }; return entries.count }

    /// The largest side a thumbnail needs so it fills a `width`×`height` point frame (scaled to
    /// fill) on a 2× display, for a picture of this shape.
    /// `fill`: scaled to fill the frame (chat thumbnails); otherwise scaled to fit (inspection).
    static func thumbnailPixels(width: CGFloat, height: CGFloat, pictureWidth: Int, pictureHeight: Int, fill: Bool = true) -> Int {
        let w = max(1, pictureWidth), h = max(1, pictureHeight)
        let longest = CGFloat(max(w, h)), scale: CGFloat = 2
        // Never larger than the picture itself.
        let byWidth = width * scale * longest / CGFloat(w), byHeight = height * scale * longest / CGFloat(h)
        let needed = fill ? max(byWidth, byHeight) : min(byWidth, byHeight)
        return Int(min(longest, max(64, needed.rounded(.up))))
    }

    func cached(_ key: Key) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        tick &+= 1; entry.tick = tick; counts.hits += 1
        return entry.image
    }

    /// A thumbnail for a `width`×`height` point frame, from cache or decoded (waiting for a
    /// free decode slot). nil when cancelled or unreadable.
    func thumbnail(_ attachment: Attachment, width: CGFloat, height: CGFloat, fill: Bool = true) async -> CGImage? {
        let key = Key(attachment, width: width, height: height, fill: fill)
        if let image = cached(key) { return image }
        guard await gate.enter() else { note { $0.cancelled += 1 }; return nil }
        defer { gate.leave() }
        note { $0.peakConcurrent = max($0.peakConcurrent, gate.inFlightApprox) }
        if Task.isCancelled { note { $0.cancelled += 1 }; return nil }
        if let image = cached(key) { return image }
        guard let image = autoreleasepool(invoking: { () -> CGImage? in
            guard let (w, h) = Self.pixelSize(attachment) else { return nil }
            return Self.decodeThumbnail(attachment, maxPixel: Self.thumbnailPixels(width: width, height: height, pictureWidth: w, pictureHeight: h, fill: fill))
        }) else { note { $0.failures += 1 }; return nil }
        insert(image, for: key)
        return image
    }

    /// The whole picture at full resolution, for an opened picture. Not cached. nil when
    /// cancelled or when the bytes don't match the picture's fingerprint.
    func full(_ attachment: Attachment) async -> CGImage? {
        guard await gate.enter() else { return nil }
        defer { gate.leave() }
        if Task.isCancelled { return nil }
        return autoreleasepool { Self.decodeFull(attachment) }
    }

    /// An opened picture: the whole picture, and the screen scale its file records (PictureScale).
    struct Opened { let image: CGImage; let recordedScale: CGFloat? }
    /// The whole picture for the viewer, with its recorded scale, both from the same checked
    /// bytes. Not cached. nil when cancelled or when the bytes don't match the fingerprint.
    func opened(_ attachment: Attachment) async -> Opened? {
        guard await gate.enter() else { return nil }
        defer { gate.leave() }
        if Task.isCancelled { return nil }
        return autoreleasepool { Self.decodeOpened(attachment) }
    }
    static func decodeOpened(_ attachment: Attachment) -> Opened? {
        guard let verified = try? attachment.readData(),
              let source = CGImageSourceCreateWithData(verified as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        return Opened(image: image, recordedScale: PictureScale.recorded(in: properties))
    }

    /// Opening a picture reads its bytes once, checks them against its SHA-256 name and size
    /// (AttachmentBytes.read), and decodes those same checked bytes. The file is never opened a
    /// second time after the check, so a file that was replaced or damaged, even by a valid
    /// picture of the same size, is refused instead of shown as the original.
    static func decodeFull(_ attachment: Attachment) -> CGImage? {
        guard let verified = try? attachment.readData(),
              let source = CGImageSourceCreateWithData(verified as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// Pixel size from the file's header (no pixels decoded).
    static func pixelSize(_ attachment: Attachment) -> (Int, Int)? {
        guard let source = source(attachment),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0 else { return nil }
        return (w, h)
    }

    private static func source(_ attachment: Attachment) -> CGImageSource? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        if let url = attachment.bytes.fileURL {
            // Thumbnails only: read the stored file itself so the whole picture is never loaded;
            // only its size is checked here (the chat only draws it). Opening, sending and
            // exporting use the fingerprint-checked bytes instead (decodeFull, readData).
            guard (try? attachment.bytes.verifyPresentIfStored()) != nil else { return nil }
            return CGImageSourceCreateWithURL(url as CFURL, options)
        }
        guard let data = try? attachment.readData() else { return nil }
        return CGImageSourceCreateWithData(data as CFData, options)
    }

    /// A thumbnail no larger than `maxPixel` on its longer side, decoded straight from the file.
    static func decodeThumbnail(_ attachment: Attachment, maxPixel: Int) -> CGImage? {
        guard let source = source(attachment), CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: maxPixel]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private func insert(_ image: CGImage, for key: Key) {
        let cost = max(1, image.bytesPerRow * image.height)
        lock.lock(); defer { lock.unlock() }
        counts.decodes += 1
        guard cost <= budget else { return }
        if let old = entries[key] { used -= old.cost }
        tick &+= 1
        entries[key] = Entry(image: image, cost: cost, tick: tick)
        used += cost
        if used > budget {
            // Oldest first, down to 90%, so the next few inserts don't each evict again.
            let target = budget * 9 / 10
            for (oldKey, entry) in entries.sorted(by: { $0.value.tick < $1.value.tick }) {
                guard used > target else { break }
                if oldKey == key { continue }
                entries[oldKey] = nil; used -= entry.cost; counts.evictions += 1
            }
        }
    }

    private func note(_ change: (inout Stats) -> Void) { lock.lock(); change(&counts); lock.unlock() }

    /// Test hook: forget everything cached.
    func reset() { lock.lock(); entries = [:]; used = 0; counts = Stats(); lock.unlock() }
}

/// A counting gate for decodes: at most `limit` at once, FIFO, and a waiter whose task is
/// cancelled leaves the queue at once without ever decoding.
final class DecodeGate: @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var running = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    init(limit: Int) { self.limit = max(1, limit) }
    var inFlightApprox: Int { lock.lock(); defer { lock.unlock() }; return running }

    /// true once a slot is held (call `leave()` after); false when cancelled while waiting.
    func enter() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if let granted = admit(id, continuation, cancelled: Task.isCancelled) { continuation.resume(returning: granted) }
            }
        } onCancel: { withdraw(id) }
    }
    /// Takes a free slot (true), refuses a cancelled request (false), or queues it (nil).
    private func admit(_ id: UUID, _ continuation: CheckedContinuation<Bool, Never>, cancelled: Bool) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        if cancelled { return false }
        if running < limit { running += 1; return true }
        waiters.append((id, continuation)); return nil
    }
    private func withdraw(_ id: UUID) {
        lock.lock()
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { lock.unlock(); return }
        let waiter = waiters.remove(at: index); lock.unlock()
        waiter.continuation.resume(returning: false)
    }
    func leave() {
        lock.lock()
        if !waiters.isEmpty { let next = waiters.removeFirst(); lock.unlock(); next.continuation.resume(returning: true) }
        else { running -= 1; lock.unlock() }
    }
}

extension AttachmentBytes {
    func verifyPresentIfStored() throws {
        if case .stored(let sha, let count, let media) = source { try media.verifyPresent(sha, byteCount: count) }
    }
}
