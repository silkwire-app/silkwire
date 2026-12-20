import Foundation
import ImageIO

/// image-drop-notice (Dec 15): a message with 3 images (2.8 MB) went over Grok's per-message
/// limit. The room told Jason "Needs attention", but Grok's own turn had the text with no
/// images and no word about them, so he answered as if he had seen them.
///
/// The rule now: a seat's images are fitted to that seat's own limit at send time. Images
/// over its size limit are shrunk once, only as much as needed and never below half their
/// longest side. Whatever still doesn't fit is left out, too many are dropped from the end,
/// and every file left out is named inside that seat's own turn. Other seats are untouched.

/// How one seat's own send counts pictures: per image, per message, or both. Nil = no bound.
struct SeatImageLimit: Equatable, Sendable {
    var maxCount: Int?
    var maxEach: Int?
    var maxTotal: Int?
    /// Grok: up to 6 images, 2 MB for all of them together (GrokImageLimit).
    static let grok = SeatImageLimit(maxCount: GrokImageLimit.maxCount, maxEach: nil, maxTotal: GrokImageLimit.maxBytes)
    /// Claude Code: up to 6 images, each at most 2 MB (NativeClaudeTransport.send).
    static let claude = SeatImageLimit(maxCount: 6, maxEach: 2 * 1024 * 1024, maxTotal: nil)
    /// Codex: each image at most 2 MB, no count of its own (NativeCodexTransport.send).
    static let codex = SeatImageLimit(maxCount: nil, maxEach: 2 * 1024 * 1024, maxTotal: nil)
    /// OpenClaw (Eve, remote teammates): each image under the gateway's own attachment limit.
    static func openClaw(_ each: Int) -> SeatImageLimit { SeatImageLimit(maxCount: nil, maxEach: each, maxTotal: nil) }
    func countFits(_ count: Int) -> Bool { maxCount.map { count <= $0 } ?? true }
    func eachFits(_ bytes: Int) -> Bool { maxEach.map { bytes <= $0 } ?? true }
    func totalFits(_ bytes: Int) -> Bool { maxTotal.map { bytes <= $0 } ?? true }
}

/// A transport whose send refuses pictures over a limit says what that limit is, so the room
/// can fit the pictures first and name the ones it leaves out.
@MainActor protocol SeatImageLimited: AnyObject {
    var imageLimit: SeatImageLimit { get }
}

extension NativeGrokTransport: SeatImageLimited { var imageLimit: SeatImageLimit { .grok } }
extension NativeClaudeTransport: SeatImageLimited { var imageLimit: SeatImageLimit { .claude } }
extension NativeCodexTransport: SeatImageLimited { var imageLimit: SeatImageLimit { .codex } }
extension NativeOpenClawTransport: SeatImageLimited { var imageLimit: SeatImageLimit { .openClaw(attachmentLimit) } }

/// What one seat didn't get of one message's pictures (fix-1). Saved on the user's message by
/// seat, so it outlives the live session and a restart.
struct MissedImages: Codable, Equatable {
    struct File: Codable, Equatable { var name: String; var countLimit: Int? }
    var offered: Int
    var fromUser: Bool
    var files: [File]
}

struct SeatImageFit: Equatable {
    enum Reason: Equatable { case size, count(Int) }
    struct Omitted: Equatable { let name: String; let reason: Reason }
    /// What goes: the originals, byte for byte, unless one had to be shrunk.
    var delivered: [Attachment]
    var omitted: [Omitted] = []
    /// Names of the images that went as smaller copies.
    var shrunk: [String] = []
    /// Images offered to this seat's send, counted as the send counts them.
    var offered: Int
    /// Who sent the pictures, for the notice: the user's name as teammates know it, or nil
    /// when Silkwire added some of them (a host screenshot).
    var sender: String?
    func from(_ sender: String?) -> SeatImageFit { var copy = self; copy.sender = sender; return copy }

    /// Fits `attachments` (pictures; anything else passes through untouched) to `limit`.
    /// Nothing over the limit: the very same array comes back.
    static func fit(_ attachments: [Attachment], limit: SeatImageLimit) -> SeatImageFit {
        let images = attachments.filter(\.isImage)
        let others = attachments.filter { !$0.isImage }
        let total = images.reduce(0) { $0 + $1.byteCount }
        if limit.countFits(images.count), images.allSatisfy({ limit.eachFits($0.byteCount) }), limit.totalFits(total) {
            return SeatImageFit(delivered: attachments, offered: images.count, sender: nil)
        }
        var shrinker = Shrinker()
        // 1. Each image over a per-image limit: the largest copy that fits, at least half size.
        var kept: [(index: Int, image: Attachment, cap: Int?)] = []   // cap = longest side it must stay within
        var omitted: [(index: Int, entry: Omitted)] = []
        for (index, image) in images.enumerated() {
            if limit.eachFits(image.byteCount) { kept.append((index, image, nil)); continue }
            if let side = shrinker.largestSide(image, fits: { limit.eachFits($0) }) { kept.append((index, image, side)) }
            else { omitted.append((index, Omitted(name: image.name, reason: .size))) }
        }
        // 2. A picture that alone is over a per-message total even at half size can never go:
        // name it now, so it doesn't push out the pictures after it.
        if let maxTotal = limit.maxTotal {
            kept.removeAll { item in
                let alone = shrinker.bytes(item.image, side: shrinker.side(item.image, scale: 0.5, cap: item.cap))
                guard alone.map({ $0 > maxTotal }) ?? true else { return false }
                omitted.append((item.index, Omitted(name: item.image.name, reason: .size)))
                return true
            }
        }
        // 3. Too many for this seat: drop from the end.
        if let maxCount = limit.maxCount, kept.count > maxCount {
            for item in kept[maxCount...] { omitted.append((item.index, Omitted(name: item.image.name, reason: .count(maxCount)))) }
            kept = Array(kept[..<maxCount])
        }
        // 4. A per-message total: one common scale for all of them, as little as needed; when
        // half size still doesn't fit, the last ones are left out (largest prefix that fits).
        var scale = 1.0
        if let maxTotal = limit.maxTotal {
            func bytes(_ items: ArraySlice<(index: Int, image: Attachment, cap: Int?)>, _ s: Double) -> Int? {
                var sum = 0
                for item in items {
                    guard let size = shrinker.bytes(item.image, side: shrinker.side(item.image, scale: s, cap: item.cap)) else { return nil }
                    sum += size
                }
                return sum
            }
            var count = kept.count
            while count > 0 {
                let prefix = kept[..<count]
                if let full = bytes(prefix, 1), full <= maxTotal { scale = 1; break }
                if let half = bytes(prefix, 0.5), half <= maxTotal {
                    var low = 0.5, high = 1.0
                    for _ in 0..<7 {
                        let mid = (low + high) / 2
                        if let b = bytes(prefix, mid), b <= maxTotal { low = mid } else { high = mid }
                    }
                    scale = low; break
                }
                count -= 1
            }
            for item in kept[count...] { omitted.append((item.index, Omitted(name: item.image.name, reason: .size))) }
            kept = Array(kept[..<count])
        }
        var delivered: [Attachment] = [], shrunk: [String] = []
        for item in kept {
            let side = shrinker.side(item.image, scale: scale, cap: item.cap)
            if let side, let copy = shrinker.copy(item.image, side: side) { delivered.append(copy); shrunk.append(item.image.name) }
            else { delivered.append(item.image) }
        }
        return SeatImageFit(delivered: delivered + others, omitted: omitted.sorted { $0.index < $1.index }.map(\.entry), shrunk: shrunk, offered: images.count, sender: nil)
    }
    static func fitInBackground(_ attachments: [Attachment], limit: SeatImageLimit) async -> SeatImageFit {
        await Task.detached(priority: .userInitiated) { fit(attachments, limit: limit) }.value
    }

    /// The line that goes inside the seat's own turn, e.g. "2 of 3 images from Jason weren't
    /// delivered (size limit): screenshot-2.png, screenshot-3.png." Nil when nothing was left out.
    var notice: String? { Self.describe(omitted, offered: offered, sender: sender, toYou: false) }
    private static func describe(_ omitted: [Omitted], offered: Int, sender: String?, toYou: Bool) -> String? {
        guard !omitted.isEmpty else { return nil }
        let reasons = Set(omitted.map { Self.words($0.reason) })
        let what = "\(omitted.count) of \(offered) image\(offered == 1 ? "" : "s")" + (sender.map { " from " + $0 } ?? "")
        let verb = (omitted.count == 1 ? "wasn't" : "weren't") + " delivered" + (toYou ? " to you" : "")
        if reasons.count == 1, let reason = reasons.first {
            return "\(what) \(verb) (\(reason)): " + omitted.map(\.name).joined(separator: ", ") + "."
        }
        return "\(what) \(verb): " + omitted.map { "\($0.name) (\(Self.words($0.reason)))" }.joined(separator: ", ") + "."
    }
    /// fix-1: what this seat missed, kept with the user's message so every later turn that
    /// replays that message (a full catch-up, a restart) says so beside it, for this seat only.
    var missed: MissedImages? {
        guard !omitted.isEmpty else { return nil }
        return MissedImages(offered: offered, fromUser: sender != nil, files: omitted.map { item in
            if case .count(let n) = item.reason { return .init(name: item.name, countLimit: n) }
            return .init(name: item.name, countLimit: nil)
        })
    }
    /// Beside a replayed message in one seat's history, e.g. "[Silkwire, for you only: 2 of 3
    /// images from Jason weren't delivered to you (size limit): a.png, b.png. …]". The sender's
    /// label is taken when the turn is built, so it follows the name-sharing setting then.
    static func historyNote(_ missed: MissedImages, sender: String) -> String? {
        let omitted = missed.files.map { Omitted(name: $0.name, reason: $0.countLimit.map { .count($0) } ?? .size) }
        guard let line = describe(omitted, offered: missed.offered, sender: missed.fromUser ? sender : nil, toYou: true) else { return nil }
        return "[Silkwire, for you only: " + line + " You never saw " + (omitted.count == 1 ? "it" : "them") + "; don't describe " + (omitted.count == 1 ? "it" : "them") + ".]"
    }
    /// The same omission, as Jason reads it on the reply: "Grok didn't get 2 of 3 images (size limit): …".
    func roomNote(seat: String) -> String? {
        guard !omitted.isEmpty else { return nil }
        let reasons = Set(omitted.map { Self.words($0.reason) })
        let what = "\(seat) didn't get \(omitted.count) of \(offered) image\(offered == 1 ? "" : "s")"
        if reasons.count == 1, let reason = reasons.first { return "\(what) (\(reason)): " + omitted.map(\.name).joined(separator: ", ") + "." }
        return "\(what): " + omitted.map { "\($0.name) (\(Self.words($0.reason)))" }.joined(separator: ", ") + "."
    }
    /// How the notice is framed in the seat's turn text.
    static func turnLine(_ notice: String) -> String {
        "\n\nSILKWIRE DELIVERY NOTICE (from Silkwire): " + notice + " Only the images attached to this turn reached you; don't describe the others."
    }
    private static func words(_ reason: Reason) -> String {
        switch reason { case .size: return "size limit"; case .count(let n): return "\(n)-image limit" }
    }

    /// Decodes each picture at most once per size tried and remembers the result.
    private struct Shrinker {
        private var longest: [UUID: Int?] = [:]
        private var made: [String: Attachment?] = [:]
        mutating func longestSide(_ image: Attachment) -> Int? {
            if let known = longest[image.id] { return known }
            var value: Int?
            if let source = CGImageSourceCreateWithData(image.data as CFData, nil),
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
               let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, width > 0, height > 0 {
                value = max(width, height)
            }
            longest[image.id] = value
            return value
        }
        /// The smallest side ever allowed: half the original longest side, rounded up.
        mutating func floorSide(_ image: Attachment) -> Int? { longestSide(image).map { max(1, ($0 + 1) / 2) } }
        /// The longest side at `scale`, within `cap`, never under half. Nil = the original, unshrunk.
        mutating func side(_ image: Attachment, scale: Double, cap: Int?) -> Int? {
            guard let original = longestSide(image), let floor = floorSide(image) else { return cap }
            let scaled = scale >= 1 ? original : max(floor, Int((Double(original) * scale).rounded(.down)))
            let side = min(scaled, cap ?? original)
            return side >= original ? nil : side
        }
        /// Bytes of the copy at `side` (nil side = the original's bytes). Nil if it can't be made.
        mutating func bytes(_ image: Attachment, side: Int?) -> Int? {
            guard let side else { return image.byteCount }
            return copy(image, side: side)?.byteCount
        }
        /// The largest side in [half, original) whose copy passes `fits`; nil if even half doesn't.
        mutating func largestSide(_ image: Attachment, fits: (Int) -> Bool) -> Int? {
            guard let original = longestSide(image), let floor = floorSide(image), floor < original,
                  let half = copy(image, side: floor), fits(half.byteCount) else { return nil }
            var low = floor, high = original   // low fits; high is the original, which doesn't
            while high - low > max(1, original / 128) {
                let mid = (low + high) / 2
                if let made = copy(image, side: mid), fits(made.byteCount) { low = mid } else { high = mid }
            }
            return low
        }
        /// One copy straight from the original (never a copy of a copy), longest side `side`.
        /// PNG stays PNG (lossless, transparency kept); JPEG stays JPEG; anything else becomes PNG.
        mutating func copy(_ image: Attachment, side: Int) -> Attachment? {
            let key = image.id.uuidString + "@" + String(side)
            if let known = made[key] { return known }
            var result: Attachment?
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary
            if let source = CGImageSourceCreateWithData(image.data as CFData, nil),
               let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) {
                let jpeg = image.mimeType == "image/jpeg"
                let data = NSMutableData()
                if let destination = CGImageDestinationCreateWithData(data, (jpeg ? "public.jpeg" : "public.png") as CFString, 1, nil) {
                    CGImageDestinationAddImage(destination, thumbnail, jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary : nil)
                    if CGImageDestinationFinalize(destination), data.length > 0 {
                        let name = jpeg || image.mimeType == "image/png" ? image.name : ((image.name as NSString).deletingPathExtension + ".png")
                        result = Attachment(id: image.id, name: name, mimeType: jpeg ? "image/jpeg" : "image/png", data: data as Data)
                    }
                }
            }
            made[key] = result
            return result
        }
    }
}
