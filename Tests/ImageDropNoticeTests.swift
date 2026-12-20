import Foundation
import AppKit
import ImageIO

// image-drop-notice (Dec 15): 3 images (2.8 MB) went over Grok's per-message limit. The room
// showed "Needs attention" to Jason, but Grok's own turn had the text with no images and no
// notice, so he answered as if he had seen them. Now each seat's pictures are fitted to its
// own limit (one shrink, never below half the longest side, never larger); whatever is still
// over is left out (too many: from the end) and named inside that seat's own turn. Other
// seats get their full set, and the room keeps "Needs attention" for the user.
// Fixture teammates only; nothing leaves the machine.

/// A teammate whose send checks pictures exactly as its limit says (as the real transports do).
@MainActor final class LimitedTeammate: NativeAgentTransport, SeatImageLimited {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    let imageLimit: SeatImageLimit
    var sends: [(request: String, text: String, attachments: [Attachment])] = []
    init(_ agent: String, limit: SeatImageLimit) { self.agent = agent; imageLimit = limit }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "fixture-limit-" + agent, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        let images = attachments.filter(\.isImage)
        guard imageLimit.countFits(images.count), images.allSatisfy({ imageLimit.eachFits($0.byteCount) }),
              imageLimit.totalFits(images.reduce(0) { $0 + $1.byteCount }) else { throw nativeInputRefusal("Fixture: over this seat's limit. Nothing sent.") }
        sends.append((requestID.lowercased(), text, attachments))
        Task { @MainActor in self.eventHandler?(.delta("Reply from " + self.agent)); self.eventHandler?(.finished(status: "completed", message: nil)) }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

/// No image limit of its own (the room sends whatever it has).
@MainActor final class OpenTeammate: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    var sends: [(request: String, text: String, attachments: [Attachment])] = []
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "fixture-open-" + agent, started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sends.append((requestID.lowercased(), text, attachments))
        Task { @MainActor in self.eventHandler?(.delta("Reply from " + self.agent)); self.eventHandler?(.finished(status: "completed", message: nil)) }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

/// Grok's live-session path (full catch-up vs only-the-gap), with Grok's real limit.
@MainActor final class LiveGrokFixture: NativeAgentTransport, GrokLiveSession, SeatImageLimited {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var imageLimit: SeatImageLimit { .grok }
    var liveSessionEpoch: String? = "fixture-epoch-1"
    var sends: [(request: String, continuing: Bool, text: String, attachments: [Attachment])] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "fixture-live-grok", started: false); identity = value; return value
    }
    func prepareLiveSession() async throws {}
    func sendLive(continuing: GrokTurnText?, epoch: String?, full: GrokTurnText, requestID: String, capabilities: String) async throws -> GrokSentTurn {
        let remembers = continuing != nil && epoch == liveSessionEpoch
        let turn = remembers ? continuing! : full
        let images = turn.attachments.filter(\.isImage)
        guard images.count <= GrokImageLimit.maxCount, images.reduce(0, { $0 + $1.byteCount }) <= GrokImageLimit.maxBytes else {
            throw nativeInputRefusal(GrokImageLimit.refusal(count: images.count, bytes: images.reduce(0) { $0 + $1.byteCount }))
        }
        sends.append((requestID.lowercased(), remembers, turn.text, turn.attachments))
        Task { @MainActor in self.eventHandler?(.delta("Reply from Grok")); self.eventHandler?(.finished(status: "completed", message: nil)) }
        return GrokSentTurn(epoch: liveSessionEpoch!, continuing: remembers, bytes: turn.text.utf8.count)
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Live only") }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct ImageDropNoticeTests {
    static let mib = 1024 * 1024
    /// The limit named in the Dec 15 report: 8 images, 2.5 MB per message.
    static let dec15 = SeatImageLimit(maxCount: 8, maxEach: nil, maxTotal: 5 * mib / 2)

    /// Random pixels compress badly: the hard case, and its PNG size tracks its area. Smooth
    /// downscaling averages single-pixel noise, so a half-size copy is ~22% of the bytes;
    /// `block` 2 (2×2 squares) keeps its half-size copy at full entropy (~75% of the bytes).
    static func noisePNG(_ width: Int, _ height: Int, _ name: String, seed start: UInt64 = 0x9E37_79B9_7F4A_7C15, block: Int = 1) throws -> Attachment {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let raw = context.data else { throw nativeFailure("no bitmap") }
        let pixels = raw.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var seed = start
        let across = (width + block - 1) / block
        var colors = [UInt8](repeating: 0, count: across * ((height + block - 1) / block) * 4)
        for index in colors.indices { seed = seed &* 6364136223846793005 &+ 1442695040888963407; colors[index] = UInt8(truncatingIfNeeded: seed >> 56) }
        for y in 0..<height { for x in 0..<width { let b = ((y / block) * across + x / block) * 4; for c in 0..<4 { pixels[(y * width + x) * 4 + c] = colors[b + c] } } }
        let data = NSMutableData()
        guard let image = context.makeImage(), let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { throw nativeFailure("no png") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw nativeFailure("png failed") }
        return Attachment(name: name, mimeType: "image/png", data: data as Data)
    }
    static func longestSide(_ attachment: Attachment) -> Int {
        guard let source = CGImageSourceCreateWithData(attachment.data as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return 0 }
        return max(w, h)
    }
    /// Bytes of a PNG copy at half the longest side, made the way the fitter makes copies.
    static func halfBytes(_ item: Attachment) -> Int {
        let side = (longestSide(item) + 1) / 2
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary
        guard let source = CGImageSourceCreateWithData(item.data as CFData, nil), let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return 0 }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return 0 }
        CGImageDestinationAddImage(destination, thumb, nil); _ = CGImageDestinationFinalize(destination); return data.length
    }
    static func bytes(_ items: [Attachment]) -> Int { items.filter(\.isImage).reduce(0) { $0 + $1.byteCount } }
    static func mb(_ n: Int) -> String { String(format: "%.2f MB", Double(n) / Double(mib)) }

    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        var checks = 0
        func check(_ value: Bool, _ label: String) throws { guard value else { throw nativeFailure("FAIL " + label) }; checks += 1; print("PASS " + label) }
        func wait(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async throws {
            let end = Date().addingTimeInterval(seconds)
            while !predicate() { guard Date() < end else { throw nativeFailure("Timed out: " + label) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        let limits: [(String, SeatImageLimit)] = [("Dec 15 (8 images, 2.5 MB per message)", dec15), ("Grok (6 images, 2 MB per message)", .grok),
                                                  ("Claude (6 images, 2 MB each)", .claude), ("Codex (2 MB each)", .codex), ("OpenClaw gateway at 1 MB each", .openClaw(mib))]
        /// Nothing is ever dropped without its name: delivered + omitted are exactly the offered images, in order.
        func accounted(_ fit: SeatImageFit, _ offered: [Attachment], _ limit: SeatImageLimit) -> Bool {
            let delivered = fit.delivered.filter(\.isImage)
            let ids = delivered.map(\.id), omittedNames = fit.omitted.map(\.name)
            let deliveredOriginals = offered.filter { ids.contains($0.id) }
            let named = (fit.notice ?? "")
            return fit.offered == offered.count && delivered.count + fit.omitted.count == offered.count
                && Set(deliveredOriginals.map(\.name)).isDisjoint(with: omittedNames)
                && offered.allSatisfy { item in ids.contains(item.id) || omittedNames.contains(item.name) }
                && fit.omitted.allSatisfy { named.contains($0.name) }
                && (fit.omitted.isEmpty == (fit.notice == nil))
                && limit.countFits(delivered.count) && delivered.allSatisfy { limit.eachFits($0.byteCount) } && limit.totalFits(bytes(delivered))
        }
        /// Shrunk copies: never below half the original longest side, never larger than the original.
        func halfOrMore(_ fit: SeatImageFit, _ offered: [Attachment]) -> Bool {
            fit.delivered.filter(\.isImage).allSatisfy { copy in
                guard let original = offered.first(where: { $0.id == copy.id }) else { return false }
                if copy.data == original.data { return true }
                let before = longestSide(original), after = longestSide(copy)
                return after < before && after * 2 >= before
            }
        }

        // MARK: 1. The Dec 15 case: 3 images, 2.8 MB, against a 2.5 MB limit: all three, one shrink.
        let dec15Images = [try noisePNG(640, 510, "screenshot-1.png", seed: 1), try noisePNG(640, 510, "screenshot-2.png", seed: 2), try noisePNG(640, 510, "screenshot-3.png", seed: 3)]
        print("INFO Dec 15 originals: \(dec15Images.map { mb($0.byteCount) }) = \(mb(bytes(dec15Images))) (GrokImageLimit reads \(GrokImageLimit.megabytes(bytes(dec15Images))))")
        try check(GrokImageLimit.megabytes(bytes(dec15Images)) == "2.8 MB" && dec15Images.allSatisfy { $0.byteCount <= Attachment.imageByteLimit }, "the Dec 15 fixture is 3 images, 2.8 MB, each within the room's own 2 MB per image")
        for (label, limit, needed) in [("Dec 15 2.5 MB limit", dec15, 2.5), ("Grok's 2 MB limit", SeatImageLimit.grok, 2.0)] {
            let fit = SeatImageFit.fit(dec15Images, limit: limit)
            let sides = fit.delivered.map(longestSide)
            print("INFO \(label): delivered \(fit.delivered.count) at \(sides) px (originals 640), \(mb(bytes(fit.delivered))); omitted \(fit.omitted.map(\.name))")
            try check(fit.delivered.count == 3 && fit.omitted.isEmpty && fit.notice == nil, "Dec 15 case against \(label): all three images are delivered, nothing omitted, no notice")
            try check(fit.shrunk == dec15Images.map(\.name) && fit.delivered.map(\.name) == dec15Images.map(\.name) && fit.delivered.map(\.id) == dec15Images.map(\.id), "\(label): each went as one smaller copy, same name and order")
            try check(limit.totalFits(bytes(fit.delivered)), "\(label): the copies fit (\(mb(bytes(fit.delivered))))")
            // Only as much as needed: area scales with bytes for noise, so the needed side is ~640·√(limit/total).
            let neededSide = Double(640) * (needed * Double(mib) / Double(bytes(dec15Images))).squareRoot()
            try check(sides.allSatisfy { Double($0) >= neededSide * 0.95 && $0 < 640 && $0 * 2 >= 640 }, "\(label): shrunk only as much as needed (≥ 95% of ~\(Int(neededSide)) px, never under half)")
            try check(accounted(fit, dec15Images, limit) && halfOrMore(fit, dec15Images), "\(label): every image accounted for")
        }

        // MARK: 2. An image needing more than half-size reduction is omitted and named, per limit.
        do {
            // Per message (Dec 15 limit, Grok): one huge picture beside a small one.
            let small = try noisePNG(200, 150, "small.png", seed: 4)
            let huge = try noisePNG(2200, 1700, "huge.png", seed: 5, block: 2)   // 3.5 MB; 2.6 MB even at half
            print("INFO huge.png: \(mb(huge.byteCount)), \(mb(halfBytes(huge))) at half size")
            try check(halfBytes(huge) > dec15.maxTotal!, "precondition: huge.png is still over 2.5 MB at half size")
            for (label, limit) in [("Dec 15 2.5 MB limit", dec15), ("Grok's 2 MB limit", SeatImageLimit.grok)] {
                let fit = SeatImageFit.fit([small, huge], limit: limit)
                try check(fit.omitted == [.init(name: "huge.png", reason: .size)] && fit.delivered.count == 1 && fit.delivered[0].data == small.data, "\(label): the picture still over at half size is omitted; the small one goes untouched")
                try check(fit.from("Jason").notice == "1 of 2 images from Jason wasn't delivered (size limit): huge.png.", "\(label): the notice names it: \(fit.from("Jason").notice ?? "nil")")
                try check(accounted(fit, [small, huge], limit), "\(label): every image accounted for")
            }
            // Per image (Claude, Codex, OpenClaw): each judged on its own.
            let shrinkable = try noisePNG(1000, 800, "fits-shrunk.png", seed: 6)       // ~2.4 MB; half ~0.6 MB
            let hopeless = try noisePNG(2000, 1600, "too-big.png", seed: 7, block: 2)  // 3.0 MB; half 2.26 MB
            let fine = try noisePNG(300, 200, "fine.png", seed: 8)
            print("INFO too-big.png: \(mb(hopeless.byteCount)), \(mb(halfBytes(hopeless))) at half; fits-shrunk.png: \(mb(shrinkable.byteCount)), \(mb(halfBytes(shrinkable))) at half")
            try check(halfBytes(hopeless) > 2 * mib && halfBytes(shrinkable) < mib && shrinkable.byteCount > 2 * mib, "precondition: too-big.png is over 2 MB at half size; fits-shrunk.png is over 2 MB whole and under 1 MB at half")
            for (label, limit) in [("Claude 2 MB each", SeatImageLimit.claude), ("Codex 2 MB each", SeatImageLimit.codex), ("OpenClaw 1 MB each", SeatImageLimit.openClaw(mib))] {
                let each = limit.maxEach!
                let offered = [shrinkable, hopeless, fine]
                let fit = SeatImageFit.fit(offered, limit: limit)
                print("INFO \(label): \(offered.map { mb($0.byteCount) }) -> \(fit.delivered.map { "\($0.name) \(mb($0.byteCount)) \(longestSide($0))px" }); omitted \(fit.omitted.map(\.name))")
                try check(fit.omitted.map(\.name) == ["too-big.png"], "\(label): only the picture still over \(mb(each)) at half size is omitted")
                try check(fit.delivered.map(\.name) == ["fits-shrunk.png", "fine.png"] && fit.delivered[1].data == fine.data && fit.shrunk == ["fits-shrunk.png"], "\(label): the over-limit one that fits at half or more goes shrunk; the one under goes byte for byte")
                try check(fit.from("Jason").notice == "1 of 3 images from Jason wasn't delivered (size limit): too-big.png.", "\(label): the notice names it")
                try check(accounted(fit, offered, limit) && halfOrMore(fit, offered), "\(label): every image accounted for, none under half size")
            }
            // A picture that can't be decoded can't be shrunk: over the limit, it is named.
            var bogus = Data([137, 80, 78, 71, 13, 10, 26, 10]); bogus.append(Data(repeating: 7, count: 3 * mib))
            let undecodable = Attachment(name: "broken.png", mimeType: "image/png", data: bogus)
            let fit = SeatImageFit.fit([undecodable], limit: .grok)
            try check(fit.delivered.isEmpty && fit.from("Jason").notice == "1 of 1 image from Jason wasn't delivered (size limit): broken.png.", "a picture that can't be read or shrunk is omitted and named, never sent over the limit")
        }

        // MARK: 3. Too many: drop from the end, and name them.
        do {
            let nine = try (1...9).map { try noisePNG(40, 30, "shot-\($0).png", seed: UInt64($0)) }
            let fit = SeatImageFit.fit(nine, limit: dec15)
            try check(fit.delivered.map(\.name) == nine.prefix(8).map(\.name) && zip(fit.delivered, nine).allSatisfy { $0.data == $1.data }, "9 images to an 8-image seat: the first eight go, byte for byte")
            try check(fit.omitted == [.init(name: "shot-9.png", reason: .count(8))], "the ninth is the one left out")
            try check(fit.from("Jason").notice == "1 of 9 images from Jason wasn't delivered (8-image limit): shot-9.png.", "the notice names the ninth: \(fit.from("Jason").notice ?? "nil")")
            for (label, limit) in [("Grok", SeatImageLimit.grok), ("Claude", SeatImageLimit.claude)] {
                let seven = Array(nine.prefix(7)), cut = SeatImageFit.fit(seven, limit: limit)
                try check(cut.omitted == [.init(name: "shot-7.png", reason: .count(6))] && cut.from(nil).notice == "1 of 7 images wasn't delivered (6-image limit): shot-7.png.", "\(label): 7 images to a 6-image seat names the seventh")
            }
            // Mixed reasons say which is which.
            let big = try noisePNG(2200, 1700, "huge.png", seed: 9, block: 2)
            let mixed = [big] + nine.prefix(8)
            let both = SeatImageFit.fit(mixed, limit: dec15)
            try check(both.from("Jason").notice == "1 of 9 images from Jason wasn't delivered (size limit): huge.png." && both.delivered.map(\.name) == nine.prefix(8).map(\.name), "a first image too big even at half is named alone and the next eight still go (no prefix pushed out): \(both.from("Jason").notice ?? "nil")")
            let tenOver = SeatImageFit.fit([big] + nine, limit: dec15)
            try check(tenOver.from("Jason").notice == "2 of 10 images from Jason weren't delivered: huge.png (size limit), shot-9.png (8-image limit).", "two reasons are named per file: \(tenOver.from("Jason").notice ?? "nil")")
        }

        // MARK: 4. Under the limit: unchanged, byte for byte.
        do {
            let pair = [try noisePNG(300, 220, "a.png", seed: 11), try noisePNG(300, 220, "b.png", seed: 12)]
            for (label, limit) in limits {
                let fit = SeatImageFit.fit(pair, limit: limit)
                try check(fit.delivered == pair && zip(fit.delivered, pair).allSatisfy { $0.data == $1.data && $0.name == $1.name && $0.mimeType == $1.mimeType } && fit.shrunk.isEmpty && fit.notice == nil, "\(label): a message under the limit goes unchanged, byte for byte")
            }
            let exactly = Attachment(name: "edge.png", mimeType: "image/png", data: pair[0].data)
            let atLimit = SeatImageLimit(maxCount: 1, maxEach: nil, maxTotal: exactly.byteCount)
            try check(SeatImageFit.fit([exactly], limit: atLimit).delivered.first?.data == exactly.data, "exactly at the limit counts as under it (the same ≤ the send uses)")
            try check(SeatImageFit.fit([], limit: .grok).notice == nil && SeatImageFit.fit([], limit: .grok).delivered.isEmpty, "no pictures, no notice")
        }

        // MARK: 5. No image is ever dropped without being named (many shapes, every limit).
        do {
            var cases = 0
            for round in 0..<6 {
                let count = 2 + round
                let offered = try (0..<count).map { try noisePNG(120 + 70 * (($0 + round) % 5), 90 + 40 * ($0 % 3), "r\(round)-\($0).png", seed: UInt64(100 + round * 10 + $0)) }
                let total = bytes(offered)
                let tight: [SeatImageLimit] = [
                    SeatImageLimit(maxCount: max(1, count - 1), maxEach: nil, maxTotal: total / 3),
                    SeatImageLimit(maxCount: nil, maxEach: offered.map(\.byteCount).max()! / 3, maxTotal: nil),
                    SeatImageLimit(maxCount: count / 2, maxEach: offered.map(\.byteCount).max()! / 2, maxTotal: total / 2),
                    SeatImageLimit(maxCount: nil, maxEach: nil, maxTotal: total / 10)]
                for limit in tight + limits.map(\.1) {
                    let fit = SeatImageFit.fit(offered, limit: limit)
                    guard accounted(fit, offered, limit), halfOrMore(fit, offered) else { throw nativeFailure("FAIL accounting, round \(round), limit \(limit): delivered \(fit.delivered.map(\.name)) omitted \(fit.omitted.map(\.name))") }
                    cases += 1
                }
            }
            try check(cases == 54, "in \(cases) fits across tight and real limits, every image is delivered within the limit or named, and no copy is under half size")
        }

        // MARK: 6. Through the room: each seat's own turn, other seats untouched.
        let user = UserIdentity.prompt
        // Grok is a room seat once he's set up (as the store does at launch).
        var grokSetup = WorkspacePreferences().grok; grokSetup.created = true; grokSetup.name = "Grok"
        let previousGrok = GrokSeat.current; GrokSeat.activate(grokSetup)
        defer { GrokSeat.activate(previousGrok) }
        var events: [[String: Any]] = []
        var limited: [String: LimitedTeammate] = [:]
        let codexSeat = OpenTeammate("codex"), live = LiveGrokFixture()
        let room = NativeRoom(emit: { events.append($0) }, factory: { agent, _ in
            switch agent {
            case "codex": return codexSeat
            case "grok": return live
            case "claude": let t = LimitedTeammate("claude", limit: dec15); limited[agent] = t; return t
            default: let t = LimitedTeammate(agent, limit: .openClaw(400_000)); limited[agent] = t; return t
            }
        })
        defer { room.close() }
        await room.dispatch(["action": "connect", "conversationID": UUID().uuidString.lowercased(), "participants": ["eve", "claude", "codex", "grok"], "projectFolders": [[String: String]]()])
        defer { if !Set(events.filter { $0["type"] as? String == "connection" && $0["state"] as? String == "connected" }.compactMap { $0["agent"] as? String }).isSuperset(of: ["eve", "claude", "codex", "grok"]) { print("INFO events: \(events)") } }
        try await wait("room connected", seconds: 15) { Set(events.filter { $0["type"] as? String == "connection" && $0["state"] as? String == "connected" }.compactMap { $0["agent"] as? String }).isSuperset(of: ["eve", "claude", "codex", "grok"]) }
        let claude = limited["claude"]!, eve = limited["eve"]!
        func of(_ id: String, _ type: String, _ agent: String? = nil) -> [[String: Any]] {
            events.filter { $0["requestId"] as? String == id && $0["type"] as? String == type && (agent == nil || $0["agent"] as? String == agent) }
        }
        func send(_ targets: [String], _ text: String, _ images: [Attachment], history: [[String: String]] = []) async throws -> String {
            let id = UUID().uuidString.lowercased()
            await room.dispatch(["action": "send", "requestId": id, "text": text, "targets": targets, "history": history, "historyTotal": history.count, "waitForBusy": true,
                                 "attachments": images.map { ["name": $0.name, "mimeType": $0.mimeType, "data": $0.data.base64EncodedString()] }])
            try await wait("every seat finished " + text) { targets.allSatisfy { of(id, "finished", $0).count == 1 } }
            return id
        }
        func noticeLine(_ text: String) -> String? {
            text.components(separatedBy: "\n").first { $0.hasPrefix("SILKWIRE DELIVERY NOTICE") }
        }
        let marker = "SILKWIRE DELIVERY NOTICE"

        // 6a. Dec 15: all three reach each seat; Grok and the 2.5 MB seat get one smaller copy each.
        let r1 = try await send(["claude", "codex", "grok"], "Dec 15: what do these three show?", dec15Images)
        try check(of(r1, "finished").allSatisfy { $0["status"] as? String == "completed" }, "Dec 15 through the room: every seat completes")
        let c1 = claude.sends.first { $0.request == r1 }!, g1 = live.sends.first { $0.request == r1 }!, o1 = codexSeat.sends.first { $0.request == r1 }!
        try check(c1.attachments.count == 3 && dec15.totalFits(bytes(c1.attachments)) && !c1.text.contains(marker), "the 2.5 MB seat gets all three, smaller, with no notice (\(mb(bytes(c1.attachments))))")
        try check(g1.attachments.count == 3 && SeatImageLimit.grok.totalFits(bytes(g1.attachments)) && !g1.text.contains(marker) && !g1.continuing, "Grok (live session, full catch-up) gets all three, smaller, with no notice (\(mb(bytes(g1.attachments))))")
        try check(o1.attachments.count == 3 && zip(o1.attachments, dec15Images).allSatisfy { $0.data == $1.data }, "a seat with room to spare gets the originals, byte for byte")
        try check(of(r1, "imagesNotDelivered").isEmpty, "nothing was left out, so the room flags nothing")

        // 6b. Six 1.9 MB screenshots: Grok's 2 MB holds four even at half size; the 5th and 6th are named in his turn only.
        let six = try (1...6).map { try noisePNG(820, 800, "shot-\($0).png", seed: UInt64(200 + $0)) }
        print("INFO six: \(six.map { mb($0.byteCount) }) = \(mb(bytes(six)))")
        try check(six.allSatisfy { $0.byteCount <= Attachment.imageByteLimit } && bytes(six) <= 12 * mib, "six screenshots pass the room's own per-image and per-message checks")
        // The room's history holds the Dec 15 message, so Grok's live session is sent only the gap.
        let r2 = try await send(["claude", "codex", "grok"], "Six screenshots for everyone", six,
                                history: [["author": ReplyScroll.userAuthor, "text": "Dec 15: what do these three show?", "state": "sent"]])
        let g2 = live.sends.first { $0.request == r2 }!, c2 = claude.sends.first { $0.request == r2 }!, o2 = codexSeat.sends.first { $0.request == r2 }!
        print("INFO Grok got \(g2.attachments.map { "\($0.name) \(longestSide($0))px" }) = \(mb(bytes(g2.attachments))), continuing \(g2.continuing); notice: \(noticeLine(g2.text) ?? "none")")
        try check(g2.continuing, "the second message went into Grok's live session as only the gap (the slim path)")
        try check(g2.attachments.map(\.name) == ["shot-1.png", "shot-2.png", "shot-3.png", "shot-4.png"] && SeatImageLimit.grok.totalFits(bytes(g2.attachments)), "Grok gets the first four, fitted to his 2 MB")
        try check(g2.attachments.allSatisfy { longestSide($0) * 2 >= 820 && longestSide($0) < 820 }, "none of Grok's copies is under half the original size")
        try check(g2.text.contains("2 of 6 images from \(user) weren't delivered (size limit): shot-5.png, shot-6.png."), "Grok's own turn names the two he didn't get")
        try check(of(r2, "imagesNotDelivered", "grok").first?["message"] as? String == "Grok didn't get 2 of 6 images (size limit): shot-5.png, shot-6.png.", "the room tells the user which images Grok didn't get")
        try check(o2.attachments.count == 6 && zip(o2.attachments, six).allSatisfy { $0.data == $1.data } && !o2.text.contains(marker), "the other teammates in the same round get their full set, untouched, with no notice")
        // The 2.5 MB seat: same story with its own numbers.
        // (The room decodes the payload into new attachments, so match by file name here.)
        let cNamed = six.filter { item in !c2.attachments.contains { $0.name == item.name } }.map(\.name)
        print("INFO the 2.5 MB seat got \(c2.attachments.map { "\($0.name) \(longestSide($0))px" }) = \(mb(bytes(c2.attachments))); notice: \(noticeLine(c2.text) ?? "none")")
        try check(cNamed == ["shot-6.png"] && dec15.totalFits(bytes(c2.attachments)), "the 2.5 MB seat gets five, fitted to its own limit")
        try check(c2.text.contains("1 of 6 images from \(user) wasn't delivered (size limit): shot-6.png."), "the 2.5 MB seat's own turn names the one it didn't get")
        try check(of(r2, "imagesNotDelivered", "codex").isEmpty, "no room note for a teammate who got everything")

        // 6c. A per-image gateway (OpenClaw at 400 KB each): one shrinks, one can't at half and is named.
        let gate = [try noisePNG(400, 300, "fits.png", seed: 300), try noisePNG(520, 420, "shrinks.png", seed: 301), try noisePNG(820, 800, "too-big.png", seed: 302)]
        let r3 = try await send(["eve", "codex"], "For Eve's gateway", gate)
        let e3 = eve.sends.first { $0.request == r3 }!, o3 = codexSeat.sends.first { $0.request == r3 }!
        print("INFO Eve got \(e3.attachments.map { "\($0.name) \(mb($0.byteCount)) \(longestSide($0))px" }); notice: \(noticeLine(e3.text) ?? "none")")
        try check(e3.attachments.map(\.name) == ["fits.png", "shrinks.png"] && e3.attachments[0].data == gate[0].data && e3.attachments[1].byteCount <= 400_000 && longestSide(e3.attachments[1]) * 2 >= 520, "Eve: the one under goes as is; the one over goes as one copy at half size or more")
        try check(e3.text.contains("1 of 3 images from \(user) wasn't delivered (size limit): too-big.png."), "Eve's own turn names the one still over at half size")
        try check(o3.attachments.count == 3 && !o3.text.contains(marker), "Codex in the same round gets all three")

        // 6d. Too many for a seat (5-image seat, six sent): the sixth is named.
        let smalls = try (1...6).map { try noisePNG(60, 40, "pic-\($0).png", seed: UInt64(400 + $0)) }
        let cardSeat = SeatImageFit.fit(smalls, limit: SeatImageLimit(maxCount: 5, maxEach: 2 * mib, maxTotal: nil)).from(user)
        try check(cardSeat.notice == "1 of 6 images from \(user) wasn't delivered (5-image limit): pic-6.png.", "a 5-image seat sent six names the sixth")

        // 6e. Under every limit: every seat gets the very same bytes and no notice in its text.
        let tiny = [try noisePNG(120, 90, "tiny-1.png", seed: 500), try noisePNG(120, 90, "tiny-2.png", seed: 501)]
        let r4 = try await send(["claude", "codex", "grok", "eve"], "Two tiny ones", tiny)
        let all4: [(String, String, [Attachment])] = [("claude", claude.sends.first { $0.request == r4 }!.text, claude.sends.first { $0.request == r4 }!.attachments),
                                                      ("eve", eve.sends.first { $0.request == r4 }!.text, eve.sends.first { $0.request == r4 }!.attachments),
                                                      ("codex", codexSeat.sends.first { $0.request == r4 }!.text, codexSeat.sends.first { $0.request == r4 }!.attachments),
                                                      ("grok", live.sends.first { $0.request == r4 }!.text, live.sends.first { $0.request == r4 }!.attachments)]
        for (agent, text, items) in all4 {
            try check(items.count == 2 && zip(items, tiny).allSatisfy { $0.data == $1.data && $0.name == $1.name && $0.mimeType == $1.mimeType } && !text.contains(marker), "\(agent): a message under its limit arrives byte for byte, with no notice")
        }
        try check(of(r4, "imagesNotDelivered").isEmpty, "nothing flagged when nothing was left out")

        // 6f. Over all four sends: every seat's received + named == offered.
        for (id, offered) in [(r1, dec15Images), (r2, six), (r3, gate), (r4, tiny)] {
            for (agent, sends) in [("claude", claude.sends.map { ($0.request, $0.text, $0.attachments) }), ("eve", eve.sends.map { ($0.request, $0.text, $0.attachments) }),
                                   ("codex", codexSeat.sends.map { ($0.request, $0.text, $0.attachments) }), ("grok", live.sends.map { ($0.request, $0.text, $0.attachments) })] {
                guard let sent = sends.first(where: { $0.0 == id }) else { continue }
                let missing = offered.filter { item in !sent.2.contains { $0.name == item.name } }
                guard missing.allSatisfy({ sent.1.contains($0.name) }), missing.isEmpty || sent.1.contains("\(missing.count) of \(offered.count) image") else {
                    throw nativeFailure("FAIL \(agent) lost \(missing.map(\.name)) without naming them")
                }
            }
        }
        try check(true, "in every send above, each seat's received images plus the ones named in its turn are exactly what was offered")

        // MARK: 7. The store: the reply keeps "Needs attention" for the user, with the names, and it's saved.
        do {
            let root = try NativeTemporaryDirectory.createWorkspace()
            let library = root.appendingPathComponent("library")
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
            var project = Project(); project.name = "Synthetic Image Project"; project.participants = ["codex", "grok"]
            var conversation = Conversation(); conversation.projectID = project.id; conversation.title = "Images"
            conversation.roomMembers = ["codex", "grok"]; conversation.recipient = "team"
            try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
            let storeGrok = LiveGrokFixture(), storeCodex = OpenTeammate("codex")
            let store = ConversationStore(directory: library, transportFactory: { agent, _ in agent == "grok" ? storeGrok as NativeAgentTransport : storeCodex }, sqlite: false)
            await store.start()
            try await wait("store connects") { !store.connecting && ["codex", "grok"].allSatisfy { store.seats[$0]?.state == "connected" } }
            store.conversation.recipient = "grok"
            store.conversation.draft = "Six for Grok"
            for item in six { try store.addAttachment(item) }
            store.send()
            try await wait("Grok's reply settles") { !store.busy && store.conversation.messages.last { $0.author == "Grok" }?.state == "completed" }
            let reply = store.conversation.messages.last { $0.author == "Grok" }!
            print("INFO stored reply: state \(reply.state); imagesNotDelivered \(reply.imagesNotDelivered ?? "nil"); detail \(reply.detail ?? "nil")")
            try check(reply.imagesNotDelivered == "Grok didn't get 2 of 6 images (size limit): shot-5.png, shot-6.png.", "the reply carries the names of the images Grok didn't get")
            try check(ConversationStore.attentionWords(reply) == "Grok didn't get every image", "the reply needs the user's attention even though it completed")
            let sent = store.conversation.messages.last { $0.author == ReplyScroll.userAuthor }
            try check(sent?.attachments?.map({ $0.byteCount }) == six.map({ $0.byteCount }), "the user's saved message keeps all six originals")
            try check(storeGrok.sends.last.map { $0.text.contains("2 of 6 images from \(UserIdentity.prompt) weren't delivered (size limit): shot-5.png, shot-6.png.") } == true, "Grok's own turn named them")
            if let i = store.conversation.messages.indices.last { store.conversation.messages[i].unread = nil }
            for i in store.conversation.messages.indices { store.conversation.messages[i].unread = nil }
            store.conversation.unread = false
            let status = store.sidebarRoomActivity(store.conversation).steady
            print("INFO sidebar: \(status.light) \(status.detail ?? "nil")")
            try check(status.detail == "Grok didn't get every image", "the room's sidebar line says so once the reply is read")
            try check(await store.saveDurably(), "the room saves")
            let saved = try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: library.appendingPathComponent("workspace.json")))
            try check(saved.conversations.flatMap(\.messages).contains { $0.imagesNotDelivered == reply.imagesNotDelivered }, "the note is saved with the reply")
            // A later message that fits clears nothing retroactively and adds no new note.
            store.conversation.draft = "One small one"
            try store.addAttachment(tiny[0])
            store.send()
            try await wait("small reply") { !store.busy && store.conversation.messages.filter { $0.author == "Grok" }.count == 2 && store.conversation.messages.last { $0.author == "Grok" }?.state == "completed" }
            try check(store.conversation.messages.last { $0.author == "Grok" }?.imagesNotDelivered == nil, "a reply whose images all arrived has no note")
            try check(store.conversation.messages.filter { $0.author == "Grok" }.first?.imagesNotDelivered != nil, "the earlier reply keeps its note")
            store.disconnect()
        }

        // Sections 8 and 9 each report their first failure and let the other run too.
        var sectionFailures: [String] = []
        // MARK: 8. fix-1: the full catch-up. A later turn that replays Jason's words (the live
        // session that remembered them is gone) must say, beside them, which files THIS seat
        // never got; a seat that got every picture gets no one else's warning.
        do {
            let phrase = "periwinkle-orrery-4417"
            let root = try NativeTemporaryDirectory.createWorkspace()
            let library = root.appendingPathComponent("library")
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
            var project = Project(); project.name = "Synthetic Catch-up Project"; project.participants = ["codex", "grok"]
            var conversation = Conversation(); conversation.projectID = project.id; conversation.title = "Catch-up"
            conversation.roomMembers = ["codex", "grok"]; conversation.recipient = "team"
            try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
            func makeStore(_ grok: LiveGrokFixture, _ codex: LimitedTeammate, at library: URL) -> ConversationStore {
                ConversationStore(directory: library, transportFactory: { agent, _ in agent == "grok" ? grok as NativeAgentTransport : codex }, sqlite: false)
            }
            /// The quoted history entry that holds the phrase (its braces): what sits "beside" it.
            func beside(_ text: String) -> String? {
                guard let at = text.range(of: phrase) else { return nil }
                let open = text[..<at.lowerBound].lastIndex(of: "{") ?? text.startIndex
                let close = text[at.upperBound...].firstIndex(of: "}") ?? text.endIndex
                return String(text[open..<close])
            }
            let missedLine = "2 of 6 images from \(user) weren't delivered to you (size limit): shot-5.png, shot-6.png."
            let grok1 = LiveGrokFixture(), codex1 = LimitedTeammate("codex", limit: .codex)
            let store = makeStore(grok1, codex1, at: library)
            await store.start()
            try await wait("catch-up store connects") { !store.connecting && ["codex", "grok"].allSatisfy { store.seats[$0]?.state == "connected" } }
            store.conversation.draft = "Catch-up phrase \(phrase): what do these six show?"
            for item in six { try store.addAttachment(item) }
            store.send()
            try await wait("first round settles") { !store.busy && store.conversation.messages.filter { ["Grok", "Codex"].contains($0.author) && $0.state == "completed" }.count == 2 }
            try check(grok1.sends.count == 1 && grok1.sends[0].attachments.map(\.name) == (1...4).map { "shot-\($0).png" } && codex1.sends.count == 1 && codex1.sends[0].attachments.count == 6,
                      "catch-up setup: Grok can't take shot-5 and shot-6; Codex gets all six")

            // The live session that remembered that turn is gone: Grok's next turn is the full catch-up.
            grok1.liveSessionEpoch = "fixture-epoch-2"
            store.conversation.draft = "A brand-new question with no pictures: what should we do next?"
            store.send()
            try await wait("second round settles") { !store.busy && grok1.sends.count == 2 && codex1.sends.count == 2 }
            let g2 = grok1.sends[1], c2 = codex1.sends[1]
            print("INFO Grok's catch-up beside the phrase: \(beside(g2.text).map { String($0.prefix(400)) } ?? "phrase missing")")
            try check(!g2.continuing && g2.attachments.isEmpty, "with the session gone, Grok's next turn is the full catch-up (no pictures in it)")
            try check(g2.text.contains(phrase), "the test phrase is in Grok's catch-up")
            try check(beside(g2.text)?.contains(missedLine) == true, "beside the phrase, Grok's catch-up names the files he missed: " + missedLine)
            try check(!g2.text.contains(marker), "the catch-up has no turn notice of its own (this turn sends no pictures)")
            try check(c2.text.contains(phrase), "the test phrase is in Codex's turn too")
            try check(!c2.text.contains("shot-5.png") && !c2.text.contains("delivered to you") && !c2.text.contains(marker), "Codex, who got every picture, gets no one else's warning")
            try check(store.conversation.messages.last { $0.author == "Grok" }?.imagesNotDelivered == nil, "the catch-up reply raises no new room note (nothing was left out of it)")

            // The same session again: only the gap goes, which doesn't replay the phrase, so no note.
            store.conversation.recipient = "grok"
            store.conversation.draft = "Another brand-new question, still no pictures"
            store.send()
            try await wait("third reply settles") { !store.busy && grok1.sends.count == 3 }
            let g3 = grok1.sends[2]
            try check(g3.continuing && !g3.text.contains(phrase) && !g3.text.contains("shot-5.png") && !g3.text.contains(marker), "a brand-new message in the same session (only the gap) has no notice")

            // A restart drops every session: the saved room still carries what Grok missed.
            try check(await store.saveDurably(), "the catch-up room saves")
            store.disconnect()
            // This process still holds the first library open (as a running app would), so the
            // relaunch opens a copy of what was saved: the same saved room, a new process's view.
            let relaunched = root.appendingPathComponent("relaunched-library")
            try FileManager.default.copyItem(at: library, to: relaunched)
            let grok2 = LiveGrokFixture(), codex2 = LimitedTeammate("codex", limit: .codex)
            let reopened = makeStore(grok2, codex2, at: relaunched)
            await reopened.start()
            do { try await wait("reopened store connects") { !reopened.connecting && ["codex", "grok"].allSatisfy { reopened.seats[$0]?.state == "connected" } } }
            catch { print("INFO reopened seats: \(["codex", "grok"].map { "\($0)=\(reopened.seats[$0]?.state ?? "none")" }) connecting \(reopened.connecting) status \(reopened.status) storageError \(reopened.storageError ?? "nil") messages \(reopened.conversation.messages.count)"); throw error }
            reopened.conversation.recipient = "team"
            reopened.conversation.draft = "After a restart: anything else?"
            reopened.send()
            try await wait("reopened round settles") { !reopened.busy && grok2.sends.count == 1 && codex2.sends.count == 1 }
            try check(!grok2.sends[0].continuing && beside(grok2.sends[0].text)?.contains(missedLine) == true, "after a restart, Grok's full catch-up still names the files he missed, beside the phrase")
            try check(codex2.sends[0].text.contains(phrase) && !codex2.sends[0].text.contains("shot-5.png") && !codex2.sends[0].text.contains("delivered to you"), "after a restart, Codex still gets no one else's warning")
            reopened.disconnect()
        } catch { sectionFailures.append("\(error)"); print("SECTION FAILED (8, full catch-up): \(error)") }

        // MARK: 9. fix-1: pictures only. No words, and every picture too big for one seat. That
        // seat's turn names each missing file; nothing is sent empty, and nothing invites a guess.
        // 9a goes through the store (a truly empty draft); 9b sends the very text the store saved
        // to a remote teammate straight through the room (the store seats remote teammates only
        // in a Staging build).
        do {
            let gateway = 300_000
            let pictures = try (1...3).map { try noisePNG(860, 660, "photo-\($0).png", seed: UInt64(900 + $0), block: 2) }
            print("INFO pictures-only: \(pictures.map { "\($0.name) \(mb($0.byteCount)), half \(mb(halfBytes($0)))" }) = \(mb(bytes(pictures)))")
            try check(pictures.allSatisfy { $0.byteCount > gateway && halfBytes($0) > gateway } && SeatImageLimit.grok.totalFits(bytes(pictures)),
                      "precondition: each picture is over a 300 KB gateway even at half size; all three fit Grok")
            let files = pictures.map(\.name)
            let allMissed = "3 of 3 images from \(user) weren't delivered (size limit): " + files.joined(separator: ", ") + "."
            func checkNoneArrived(_ label: String, _ sent: (request: String, text: String, attachments: [Attachment])) throws {
                print("INFO \(label)'s pictures-only turn ends: …\(String(sent.text.suffix(420)))")
                try check(sent.attachments.isEmpty && !sent.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(label): nothing fits, so no pictures go, and the request isn't empty")
                try check(sent.text.contains(allMissed), "\(label)'s own turn names each missing file: " + allMissed)
                try check(sent.text.contains("don't describe"), "\(label) is told not to describe pictures it never got")
                try check(!sent.text.contains("has 3 images attached") && !sent.text.contains("Silkwire sent them to your gateway"), "\(label)'s turn never says the pictures were attached or sent")
                try check(!sent.text.contains("Please review the attached files"), "\(label)'s turn has no automatic 'attached files' words (fix-2)")
            }

            // 9a. Through the store: Eve's gateway can't take any of them; Grok and Codex take all three.
            let root = try NativeTemporaryDirectory.createWorkspace()
            let library = root.appendingPathComponent("library")
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
            let members = ["eve", "codex", "grok"]
            var project = Project(); project.name = "Synthetic Pictures Project"; project.participants = members
            var conversation = Conversation(); conversation.projectID = project.id; conversation.title = "Pictures"
            conversation.roomMembers = members; conversation.recipient = "team"
            try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
            let grok = LiveGrokFixture(), codex = LimitedTeammate("codex", limit: .codex), eve = LimitedTeammate("eve", limit: .openClaw(gateway))
            let store = ConversationStore(directory: library, transportFactory: { agent, _ in
                switch agent { case "grok": return grok; case "codex": return codex; default: return eve }
            }, sqlite: false)
            await store.start()
            do { try await wait("pictures store connects") { !store.connecting && members.allSatisfy { store.seats[$0]?.state == "connected" } } }
            catch { print("INFO seats: \(members.map { "\($0)=\(store.seats[$0]?.state ?? "none")" }) status \(store.status)"); throw error }
            store.conversation.draft = ""
            for item in pictures { try store.addAttachment(item) }
            try check(store.canSubmit, "Send is enabled for pictures with no words")
            store.send()
            try await wait("pictures-only round settles") { !store.busy && [grok.sends.count, codex.sends.count, eve.sends.count].allSatisfy { $0 == 1 } }
            try checkNoneArrived("Eve", eve.sends[0])
            try check(grok.sends[0].attachments.map(\.name) == files && codex.sends[0].attachments.map(\.name) == files
                      && !grok.sends[0].text.contains(marker) && !codex.sends[0].text.contains(marker), "Grok and Codex get all three, with no warning")
            let flagged = store.conversation.messages.filter { $0.author != ReplyScroll.userAuthor && $0.imagesNotDelivered != nil }
            try check(flagged.count == 1 && flagged[0].author == names["eve"] && flagged[0].state == "completed", "the room flags exactly the teammate who got none")
            let saidText = store.conversation.messages.last { $0.author == ReplyScroll.userAuthor }?.text ?? ""
            print("INFO the store sent the empty draft as: \(saidText)")
            store.disconnect()

            // 9b. The same message to a remote teammate (its prompt has its own pictures line). The
            // store marks words it supplied ("textIsFiller"), as it does for 9a's message.
            let hedy = RemoteOpenClawConnection(name: "Hedy", host: "10.23.42.213", user: "openclaw", localPort: 18790, privateKeyPath: "/synthetic/ssh-key", knownHostsPath: "/synthetic/known-hosts")
            RemoteOpenClawCatalog.records = [hedy]
            defer { RemoteOpenClawCatalog.records = [] }
            let remote = hedy.agent
            var remoteEvents: [[String: Any]] = []
            let far = LimitedTeammate(remote, limit: .openClaw(gateway)), farCodex = LimitedTeammate("codex", limit: .codex)
            let farRoom = NativeRoom(emit: { remoteEvents.append($0) }, factory: { agent, _ in agent == remote ? far : farCodex })
            defer { farRoom.close() }
            await farRoom.dispatch(["action": "connect", "conversationID": UUID().uuidString.lowercased(), "participants": [remote, "codex"], "projectFolders": [[String: String]]()])
            try await wait("remote room connected", seconds: 15) { Set(remoteEvents.filter { $0["type"] as? String == "connection" && $0["state"] as? String == "connected" }.compactMap { $0["agent"] as? String }).isSuperset(of: [remote, "codex"]) }
            let id = UUID().uuidString.lowercased()
            await farRoom.dispatch(["action": "send", "requestId": id, "text": saidText, "textIsFiller": true, "targets": [remote, "codex"], "history": [[String: String]](), "historyTotal": 0, "waitForBusy": true,
                                    "attachments": pictures.map { ["name": $0.name, "mimeType": $0.mimeType, "data": $0.data.base64EncodedString()] }])
            try await wait("remote round finished") { [remote, "codex"].allSatisfy { agent in remoteEvents.contains { $0["requestId"] as? String == id && $0["type"] as? String == "finished" && $0["agent"] as? String == agent } } }
            try check(!saidText.isEmpty && far.sends.count == 1, "the remote teammate got the store's own words for an empty draft")
            try checkNoneArrived("The remote teammate", far.sends[0])
            try check(farCodex.sends.first?.attachments.count == 3 && farCodex.sends.first.map { !$0.text.contains(marker) } == true, "Codex beside the remote teammate gets all three, with no warning")
        } catch { sectionFailures.append("\(error)"); print("SECTION FAILED (9, pictures only): \(error)") }
        // MARK: 10. fix-2: Silkwire's "attached files" words go only to a seat that gets a picture.
        // The store marks the words it supplies; the room never decides by the words themselves.
        do {
            // Every check here runs, so a red run shows each numbered case's own result.
            var missed: [String] = []
            func expect(_ value: Bool, _ label: String) { if value { checks += 1; print("PASS " + label) } else { missed.append(label); print("FAIL " + label) } }
            let filler = "Please review the attached files."
            let header = NativeRoom.currentRequestHeader
            let pictures = try (1...3).map { try noisePNG(860, 660, "photo-\($0).png", seed: UInt64(900 + $0), block: 2) }
            let files = pictures.map(\.name)
            let root = try NativeTemporaryDirectory.createWorkspace()
            let library = root.appendingPathComponent("library")
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
            let members = ["eve", "claude", "codex", "grok"]
            var project = Project(); project.name = "Synthetic Filler Project"; project.participants = members
            var conversation = Conversation(); conversation.projectID = project.id; conversation.title = "Filler"
            conversation.roomMembers = members; conversation.recipient = "team"
            try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
            // Eve's 300 KB gateway takes none; a one-picture seat takes the first; Codex and Grok take all three.
            let grok = LiveGrokFixture(), codex = LimitedTeammate("codex", limit: .codex), eve = LimitedTeammate("eve", limit: .openClaw(300_000))
            let one = LimitedTeammate("claude", limit: SeatImageLimit(maxCount: 1, maxEach: 2 * mib, maxTotal: nil))
            let store = ConversationStore(directory: library, transportFactory: { agent, _ in
                switch agent { case "grok": return grok; case "codex": return codex; case "claude": return one; default: return eve }
            }, sqlite: false)
            await store.start()
            try await wait("filler store connects") { !store.connecting && members.allSatisfy { store.seats[$0]?.state == "connected" } }
            func round(_ words: String, _ n: Int) async throws {
                store.conversation.draft = words
                for item in pictures { try store.addAttachment(item) }
                store.send()
                try await wait("filler round \(n) settles") { !store.busy && [grok.sends.count, codex.sends.count, eve.sends.count, one.sends.count].allSatisfy { $0 == n } }
            }
            func message(_ text: String) -> String? {
                guard let at = text.range(of: header + "\n") else { return nil }
                let rest = text[at.upperBound...]
                return String(rest[..<(rest.range(of: "\n\n")?.lowerBound ?? rest.endIndex)])
            }
            let allMissed = "3 of 3 images from \(user) weren't delivered (size limit): " + files.joined(separator: ", ") + "."

            // Round 1: pictures only.
            try await round("", 1)
            let e1 = eve.sends[0], s1 = one.sends[0]
            print("INFO round 1, Eve's current request: \(message(e1.text).map { "\"\($0)\"" } ?? "missing")")
            expect(e1.attachments.isEmpty && !e1.text.contains(filler) && e1.text.contains(allMissed) && !e1.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      "1. pictures only, a seat gets none: no automatic 'attached files' words, the notice names all three, and the request isn't empty")
            expect(message(e1.text) == "", "1. that seat's current request carries no words of Silkwire's")
            print("INFO round 1, the one-picture seat: \(s1.attachments.map(\.name)); current request \(message(s1.text).map { "\"\($0)\"" } ?? "missing")")
            expect(s1.attachments.map(\.name) == ["photo-1.png"] && s1.attachments[0].data == pictures[0].data && message(s1.text) == filler
                      && s1.text.contains("2 of 3 images from \(user) weren't delivered (1-image limit): photo-2.png, photo-3.png."),
                      "2. pictures only, a seat gets some: the words go with the picture that arrived, and the notice names the rest")
            for (label, sent) in [("Grok", (grok.sends[0].text, grok.sends[0].attachments)), ("Codex", (codex.sends[0].text, codex.sends[0].attachments))] {
                expect(sent.1.count == 3 && zip(sent.1, pictures).allSatisfy { $0.data == $1.data } && message(sent.0) == filler && !sent.0.contains(marker),
                          "3. pictures only, \(label) gets all three: unchanged, no notice")
            }
            expect(store.conversation.messages.last { $0.author == ReplyScroll.userAuthor }?.text == filler, "the saved message reads as before")

            // Round 2: words and pictures. Jason's words go byte for byte, to every seat.
            let words = "Words and pictures: café ☕️  two spaces,\n\tand a tab line — Please review the attached files."
            try await round(words, 2)
            for (label, text) in [("Eve", eve.sends[1].text), ("the one-picture seat", one.sends[1].text), ("Grok", grok.sends[1].text), ("Codex", codex.sends[1].text)] {
                expect(text.contains(header + "\n" + words + "\n"), "4. words plus pictures: \(label) gets Jason's text byte for byte")
            }
            expect(eve.sends[1].text.contains("3 of 3 images from \(user) weren't delivered (size limit)"), "4. Eve's notice is still there, separate from his words")
            let eveHistory = eve.sends[1].text.components(separatedBy: header).first ?? ""
            expect(eveHistory.contains("[Silkwire, for you only: " + allMissed.replacingOccurrences(of: "weren't delivered", with: "weren't delivered to you")) && !eveHistory.contains(filler),
                      "Eve's history quotes the pictures-only message as the note alone, without Silkwire's words")

            // Round 3: Jason types Silkwire's very words himself; Eve gets none of the pictures.
            try await round(filler, 3)
            let e3 = eve.sends[2]
            print("INFO round 3, Eve's current request: \(message(e3.text).map { "\"\($0)\"" } ?? "missing")")
            expect(message(e3.text) == filler && e3.text.contains(header + "\n" + filler + "\n") && e3.attachments.isEmpty,
                      "5. Jason typed \"\(filler)\" and Eve got none of the pictures: his sentence arrives byte for byte")
            expect(e3.text.contains(SeatImageFit.turnLine(allMissed)), "5. the notice is separate and names every missing file")
            expect(await store.saveDurably(), "the filler room saves")
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: library.appendingPathComponent("workspace.json"))) as? [String: Any]
            let sentMessages = ((saved?["conversations"] as? [[String: Any]])?.first?["messages"] as? [[String: Any]] ?? []).filter { $0["author"] as? String == ReplyScroll.userAuthor }
            expect(sentMessages.count == 3 && sentMessages.map { $0["textIsFiller"] as? Bool == true } == [true, false, false],
                      "only the pictures-only message is marked as Silkwire's words; the typed ones aren't, though one says the same")
            store.disconnect()
            if !missed.isEmpty { throw nativeFailure("FAIL \(missed.count) check(s): " + missed.joined(separator: " | ")) }
        } catch { sectionFailures.append("\(error)"); print("SECTION FAILED (10, filler): \(error)") }
        if !sectionFailures.isEmpty { throw nativeFailure("FAIL \(sectionFailures.count) fix-1 section(s): " + sectionFailures.joined(separator: " | ")) }
        print("PASS: \(checks) image-drop-notice checks")
    }
}
