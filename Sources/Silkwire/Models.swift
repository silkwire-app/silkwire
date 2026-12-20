import Foundation
import Combine
import AppKit
import ImageIO
import Darwin
import UniformTypeIdentifiers

struct UsageWindow: Codable, Identifiable, Equatable {
    var label: String
    var remainingPercent: Double
    var resetsAt: Double?
    var id: String { label }
}
struct ConnectionModel: Codable, Identifiable {
    var id: String
    var name: String
    var efforts: [String]
    /// Claude `list_models` sets this only when the row says `supportsFastMode: true`.
    /// Nil means the catalog did not say this model can take Fast.
    var supportsFastMode: Bool? = nil
}
struct ConnectionDetail: Codable, Identifiable {
    var agent: String
    var installed: Bool
    var signedIn: Bool
    var account: String
    var model: String
    var effort: String
    var speed: String
    var permissions: String
    var usage: [UsageWindow]
    var models: [ConnectionModel]
    var note: String?
    var checkedAt: Date? = nil
    /// When the provider gave `usage` (sidebar-usage-1). Nil: at the check itself (`checkedAt`).
    /// Claude's meters from its last reply carry that reply's time, not the check's.
    var usageReadAt: Date? = nil
    var accountStatus: ConnectorStatus? = nil
    var remoteSavedSignIn: RemoteSavedSignIn? = nil
    /// Old payloads with false only prove that confirmation is absent.
    var connectorStatus: ConnectorStatus {
        if !installed { return .missing }
        if let accountStatus { return accountStatus }
        return signedIn ? .confirmed : .unavailable
    }
    mutating func recordAccountStatus(_ status: ConnectorStatus) {
        accountStatus = status; signedIn = status == .confirmed
    }
    var id: String { agent }
}
/// Where an attachment's bytes are. New attachments (and every attachment in a workspace.json
/// library) hold their bytes inline. In an SQLite library a picture is a reference to its
/// content-addressed file in the library's Media store: the bytes are read only when they are
/// needed (sending, exporting, opening, making a thumbnail) and are not kept in memory
/// (pictures-lazy-1). Immutable, so copies of an Attachment share it safely.
final class AttachmentBytes: @unchecked Sendable {
    enum Source { case inline(Data), stored(sha256: String, byteCount: Int, media: LibraryMedia) }
    let source: Source
    private let lock = NSLock()
    private var inlineDigest: String?
    init(_ source: Source) { self.source = source }
    var byteCount: Int {
        switch source { case .inline(let data): data.count; case .stored(_, let count, _): count }
    }
    /// SHA-256 of the bytes. For a stored picture this is its Media name (no read); for inline
    /// bytes it is computed once.
    var sha256: String {
        switch source {
        case .stored(let sha, _, _): return sha
        case .inline(let data):
            lock.lock(); defer { lock.unlock() }
            if let inlineDigest { return inlineDigest }
            let digest = FolderMedia.digest(data); inlineDigest = digest; return digest
        }
    }
    var isStored: Bool { if case .stored = source { true } else { false } }
    /// The bytes, read from Media for a stored picture and checked against their name, so a
    /// damaged or missing file is an error, never different or empty bytes.
    func read() throws -> Data {
        switch source {
        case .inline(let data): return data
        case .stored(let sha, let count, let media):
            let data = try media.load(sha)
            guard data.count == count else { throw LibraryDatabase.Failure("Attachment \(sha) is damaged on disk.") }
            return data
        }
    }
    /// The stored file, when the media store is a folder (lets ImageIO read a thumbnail
    /// straight from disk without loading the whole file into memory).
    var fileURL: URL? {
        if case .stored(let sha, _, let media) = source, let folder = media as? FolderMedia { return folder.url(for: sha) }
        return nil
    }
}

extension CodingUserInfoKey {
    /// Decoding: the LibraryMedia that reference-form attachments (mediaSHA256 + mediaByteCount)
    /// point into. Without it a reference is refused, so bytes are never silently missing.
    static let attachmentMedia = CodingUserInfoKey(rawValue: "silkwire.attachmentMedia")!
    /// Encoding: true writes stored pictures as references instead of base64 bytes. Only the
    /// SQLite persister sets it; every other encoding (exports, workspace.json, payloads) keeps
    /// complete bytes.
    static let attachmentReferences = CodingUserInfoKey(rawValue: "silkwire.attachmentReferences")!
}

struct Attachment: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var mimeType: String
    private(set) var bytes: AttachmentBytes
    init(id: UUID = UUID(), name: String, mimeType: String, data: Data) {
        self.id = id; self.name = name; self.mimeType = mimeType; bytes = AttachmentBytes(.inline(data))
    }
    /// A picture already in a Media store, by its SHA-256 name and size.
    init(id: UUID, name: String, mimeType: String, storedSHA256 sha: String, byteCount: Int, media: LibraryMedia) {
        self.id = id; self.name = name; self.mimeType = mimeType; bytes = AttachmentBytes(.stored(sha256: sha, byteCount: byteCount, media: media))
    }
    /// The complete bytes. A stored picture is read from disk on every access and not kept;
    /// use `byteCount` for sizes. A picture that cannot be read gives empty data (and the
    /// send path refuses empty pictures); use `readData()` where an error can be shown.
    var data: Data {
        get { (try? bytes.read()) ?? Data() }
        set { bytes = AttachmentBytes(.inline(newValue)) }
    }
    func readData() throws -> Data { try bytes.read() }
    var byteCount: Int { bytes.byteCount }
    var isStored: Bool { bytes.isStored }
    /// The same attachment, now held as a reference into `media` (whose file has these bytes).
    func stored(sha256 sha: String, media: LibraryMedia) -> Attachment {
        Attachment(id: id, name: name, mimeType: mimeType, storedSHA256: sha, byteCount: byteCount, media: media)
    }
    static func == (a: Attachment, b: Attachment) -> Bool {
        guard a.id == b.id, a.name == b.name, a.mimeType == b.mimeType else { return false }
        if a.bytes === b.bytes { return true }
        switch (a.bytes.source, b.bytes.source) {
        case (.inline(let x), .inline(let y)): return x == y
        default: return a.byteCount == b.byteCount && a.bytes.sha256 == b.bytes.sha256
        }
    }
    enum CodingKeys: String, CodingKey { case id, name, mimeType, data, mediaSHA256, mediaByteCount }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id); name = try c.decode(String.self, forKey: .name); mimeType = try c.decode(String.self, forKey: .mimeType)
        if c.contains(.data) {
            bytes = AttachmentBytes(.inline(try c.decode(Data.self, forKey: .data)))
        } else {
            let sha = try c.decode(String.self, forKey: .mediaSHA256), count = try c.decode(Int.self, forKey: .mediaByteCount)
            guard FolderMedia.isValidDigest(sha), count >= 0 else { throw LibraryDatabase.Failure("An attachment reference is invalid.") }
            guard let media = decoder.userInfo[.attachmentMedia] as? LibraryMedia else { throw LibraryDatabase.Failure("An attachment reference needs its library's media store.") }
            bytes = AttachmentBytes(.stored(sha256: sha, byteCount: count, media: media))
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(name, forKey: .name); try c.encode(mimeType, forKey: .mimeType)
        if case .stored(let sha, let count, _) = bytes.source, encoder.userInfo[.attachmentReferences] as? Bool == true {
            try c.encode(sha, forKey: .mediaSHA256); try c.encode(count, forKey: .mediaByteCount)
        } else {
            try c.encode(try bytes.read(), forKey: .data)
        }
    }
    var isImage: Bool { mimeType.hasPrefix("image/") }
    var text: String { String(data: data, encoding: .utf8) ?? "" }
    static func failure(_ message: String) -> NSError { NSError(domain: "Silkwire", code: 4, userInfo: [NSLocalizedDescriptionKey: message]) }
    static func load(_ url: URL) throws -> Attachment {
        let accessed = url.startAccessingSecurityScopedResource(); defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw failure("Folders and aliases can't be attached. Choose the file itself.") }
        let isImageFile = imageExtensions.contains(url.pathExtension.lowercased())
        guard (values.fileSize ?? Int.max) <= (isImageFile ? imageFileByteLimit : 10 * 1024 * 1024) else { throw failure(isImageFile ? "This photo is over 100 MB, which is too big to attach." : "This file is over 10 MB, which is too big to attach.") }
        if isImageFile { return try fromImageFile(url) }
        let data = try Data(contentsOf: url)
        return try fromTextFile(name: url.lastPathComponent, data: data)
    }
    static let textCharacterLimit = 12_000
    static func fromTextFile(name: String, data: Data) throws -> Attachment {
        let supported = ["txt", "md", "csv", "json", "log", "swift", "js", "mjs", "ts", "tsx", "py", "html", "css", "xml", "yaml", "yml"]
        guard supported.contains((name as NSString).pathExtension.lowercased()), let text = String(data: data, encoding: .utf8), !text.contains("\0"), text.utf16.count <= textCharacterLimit else { throw failure("Unsupported file: \(name). Use an image or UTF-8 text/code file up to 12,000 characters. PDF, Office, audio, video and archives are not supported by this preview.") }
        return Attachment(name: name, mimeType: "text/plain", data: data)
    }
    /// Image files are shrunk before attaching, so the original may be much larger than the attachment.
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "tiff", "tif", "webp", "gif", "bmp"]
    static let imageFileByteLimit = 100 * 1024 * 1024
    static let imageByteLimit = 2 * 1024 * 1024
    static let minimumImageSide: CGFloat = 480
    /// Decodes a downsized copy straight from the file, so a very large photo is never fully
    /// decoded in memory before it is shrunk. It also honours the photo's saved rotation.
    static let imagePixelLimit = 100_000_000
    static func fromImageFile(_ url: URL, maxPixels: Int = imagePixelLimit) throws -> Attachment {
        let unreadable = failure("This image can't be read. Try exporting it as a PNG or JPEG first.")
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary), CGImageSourceGetCount(source) > 0 else { throw unreadable }
        // Read the image's stated size from its header before decoding any pixels, so an
        // enormous image is refused cheaply. Not every format decodes a small preview cheaply.
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              pixelWidth > 0, pixelHeight > 0 else { throw unreadable }
        guard pixelWidth <= 30000, pixelHeight <= 30000, pixelWidth * pixelHeight <= maxPixels else { throw failure("This image is too large to open safely. Try exporting a smaller copy first.") }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw unreadable }
        return try fromImage(NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height)), name: url.lastPathComponent)
    }
    static func fromImage(_ image: NSImage, name: String = "Pasted image.png") throws -> Attachment {
        guard image.size.width > 0, image.size.height > 0, image.size.width <= 30000, image.size.height <= 30000 else { throw failure("This image can't be read. Try exporting it as a PNG or JPEG first.") }
        // Camera photos compress poorly as PNG, so a 1600-pixel photo is often over the limit.
        // Shrink step by step until it fits, instead of asking Jason to make a smaller copy.
        let longestSide = max(image.size.width, image.size.height)
        var target = min(1600, longestSide)
        while true {
            let scale = target / longestSide
            let width = max(1, Int((image.size.width * scale).rounded())), height = max(1, Int((image.size.height * scale).rounded()))
            let png = try pngData(image, width: width, height: height)
            if png.count <= imageByteLimit { return Attachment(name: name, mimeType: "image/png", data: png) }
            guard target > minimumImageSide else { break }
            target = max(minimumImageSide, (target * 0.8).rounded(.down))
        }
        throw failure("This image is still over 2 MB after shrinking it, so it can't be attached. Try a screenshot of it instead.")
    }
    private static func pngData(_ image: NSImage, width: Int, height: Int) throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw failure("Image conversion failed.") }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height)); context.flushGraphics(); NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw failure("Image conversion failed.") }
        return png
    }
}
struct Message: Codable, Identifiable, Equatable {
    var id = UUID()
    var author: String
    var text: String
    var state: String
    var requestId: String?
    var detail: String?
    var openRouterReceipt: OpenRouterReceipt?
    var providerFailure: ProviderTurnFailure? = nil
    var workspaceNotice: String? = nil
    /// A teammate's reply only: why the message didn't reach them, with the one thing to do (eve-busy-1).
    var sendProblem: TeammateSendProblem? = nil
    /// Model the provider said it ran for this reply (display label). Nil when unknown.
    /// Drawn on the bubble as "Hedy · GLM-5.3 Flash"; Teammates rows read the latest one
    /// as "Last reply: …". Never filled in from the selected default.
    var replyModel: String? = nil
    /// Invited display names used in this reply’s validated handoffs.
    var handoffNames: [String: String]? = nil
    var createdAt: Date? = Date()
    /// A teammate reply's own turn: from "started" (not from being queued) to its end.
    /// Shown as "took 1:42" so a slow reply can be told from a long wait in line (Nov 19).
    var startedAt: Date? = nil
    var finishedAt: Date? = nil
    var attachments: [Attachment]? = nil
    /// Jason's read marker for teammate replies (ReadMarks). nil = no marker (older messages).
    var unread: Bool? = nil
    /// A question this reply puts to Jason (JasonAsks); open until answered or dismissed.
    var ask: JasonAsk? = nil
    /// Jason's message only: the question this message was sent to answer (a click's "2. Folded
    /// sheet", or a draft begun from that question). Nil for ordinary typed words.
    var answersAsk: UUID? = nil
    /// The paused result this explicit user Continue answers.
    var resumesBackgroundJob: UUID? = nil
    /// The exact tasks named when a bare Continue needed clarification.
    var backgroundJobChoices: [UUID]? = nil
    /// Jason's message only: each teammate's model, effort and speed in this room when Send
    /// was pressed (non-default ones). Later changes never rewrite it.
    var settings: [String: RoomTeammateSetting]? = nil
    /// Memory writes from this reply that were held back, not saved: the reply was written with
    /// context from before a Forget (MemoryProvenance). Only the user's Save puts one into memory
    /// or onto today's page; Discard drops it. Never sent back to teammates.
    var heldMemory: [HeldMemoryWrite]? = nil
    /// focused-update-1: @ handoffs (or Jason's own recipients) this message didn't reach, and
    /// why. Shown on the message with a one-click send; nothing is dropped without a word.
    var missedHandoffs: [MissedHandoff]? = nil
    /// image-drop-notice: a teammate reply only. Pictures on the message this reply answers that
    /// didn't fit the teammate's own limit and weren't delivered, by name ("Grok didn't get 2 of
    /// 3 images (size limit): a.png, b.png."). The teammate's turn named them too. Keeps the
    /// reply at "Needs attention" for the user even when the reply itself completed.
    var imagesNotDelivered: String? = nil
    /// image-drop-notice fix-1: the user's message only. Which of its pictures each seat didn't
    /// get, by seat ("grok"). Every later turn that replays this message to that seat says so
    /// beside it; other seats never see another's entry.
    var imagesMissed: [String: MissedImages]? = nil
    /// image-drop-notice fix-2: the user's message only. True when Silkwire supplied these words
    /// because the user sent pictures with none ("Please review the attached files."). Set by the
    /// store where it makes that text, never inferred from the words: the user may type them too.
    var textIsFiller: Bool? = nil
    /// A teammate reply only: what is tucked under its closed Details (ReplyTidy). Set on every reply
    /// this Silkwire finishes; nil on older ones.
    var replyDetails: ReplyDetails? = nil
    /// Keep protocol bytes for terminal processing, but filter every transcript,
    /// search highlight and Copy surface, including old completed replies.
    /// Whether forDisplay hides markers in this message: a local teammate's words.
    /// Remote teammates have no markers, so anything like one in their text is their words.
    /// Saved local OpenClaw replies used this label before neutral defaults.
    var replyDurationLabel: String? {
        guard let startedAt, let finishedAt, finishedAt >= startedAt else { return nil }
        let seconds = Int(finishedAt.timeIntervalSince(startedAt).rounded())
        return seconds < 60 ? "\(seconds)s" : "\(seconds / 60):" + String(format: "%02d", seconds % 60)
    }
    var displayHidesMarkers: Bool { LocalOpenClawSeat.authorAliases.contains(author) || GrokSeat.authorAliases.contains(author) || agents.contains(where: { names[$0] == author && !RemoteTeammatePolicy.isRemote($0) }) || SeatNames.renamable.contains(where: { SeatNames.aliases($0).contains(author) }) }
    var forDisplay: Message {
        guard displayHidesMarkers else { return ReplyTidy.shown(self) }
        var result = self
        result.text = TeammateAsks.visibleText(JasonAsks.visibleText(TeamMemory.visibleText(text, streaming: state == "streaming"), streaming: state == "streaming"), streaming: state == "streaming")
        return ReplyTidy.shown(result)
    }
}
/// One name a message's @ (or Jason's chip) didn't reach.
struct MissedHandoff: Codable, Equatable {
    var seat: String
    var name: String
    var reason: String
    /// False when there is nobody to send to from here (not a member of this room).
    var sendable: Bool
    /// Set once Jason used the one-click send.
    var sent: Bool? = nil
}
struct ProviderIdentity: Codable {
    var id: String
    var started: Bool?
    var model: String?
    var runId: String?
    var requestId: String?
    var turnId: String?
    /// Eve's session key comes from the conversation, so a fresh session needs a new number.
    var sessionEpoch: Int?
    /// Exact completed remote turn retained for a reconnect/history proof, never replay.
    var lastCompletedRunID: String?
    var lastCompletedRequestID: String?
}
struct HistoryContextSnapshot: Codable {
    var supplied: Int
    var total: Int
    var shortened: Bool
    var requestID: String
    var recordedAt = Date()
    var capabilityHash: String?
    var folderCount: Int?
    var components: [String: Int]?
    var promptCharacters: Int?
    var imageAttachmentBytes: Int?
}
struct Conversation: Codable, Identifiable {
    var id = UUID()
    var projectID: UUID?
    var archived = false
    var draftAttachments: [Attachment] = []
    var unread = false
    var title = "Team conversation"
    var createdAt = Date()
    var updatedAt = Date()
    var draft = ""
    var recipient = "team"
    var messages: [Message] = []
    var identities: [String: ProviderIdentity] = [:]
    var historyContext: [String: HistoryContextSnapshot]?
    var memoryDeliveries: [MemoryDelivery]?
    /// An addition Jason sent while the team was working, saved until it is delivered.
    var queuedText: String?
    var queuedAttachments: [Attachment]?
    /// Set for a one-on-one chat: only this teammate is connected and gets focused instructions.
    var focusedAgent: String?
    /// Explicit membership for newly created Rooms; nil preserves legacy behavior.
    var roomMembers: [String]?
    /// Explicit removals, separate from teammates who were never in this room.
    var removedRoomMembers: [String]?
    /// This draft answers one exact question; its author receives this message only.
    var draftAskID: UUID?
    /// Explicit per-room remote membership; absent in legacy rooms means none.
    var remoteParticipants: [String]?
    /// OpenRouter teammates Jason added to this shared room, each with what they may see
    /// (openrouter-citizens). Never filled in automatically; absent means none.
    var openRouterMembers: [OpenRouterRoomMember]?
    /// Teammates' background job cards (BackgroundJobDesk). The host owns the work.
    var backgroundJobs: [BackgroundJobCard]?
    var backgroundJobChains: [String: BackgroundJobChain]?
    /// Picks saved by the Team panel preview, before app defaults existed (9b9888f and earlier).
    /// Kept exactly as saved and shown as "earlier preview picks", but they are not overrides:
    /// nothing turns them into one without Jason choosing it in the Team panel.
    var teamSettings: [String: RoomTeammateSetting]?
    /// This room's own choices, by teammate and per setting. A nil field follows the app default
    /// (Settings › Teammates); an app-default change never rewrites a field saved here.
    var teamOverrides: [String: RoomTeammateSetting]?
    var conversationRounds: Int?
    var rounds: ConversationRounds?
    /// The archived room holding this room's earlier messages (RoomHistoryCap).
    var archiveRoomID: UUID?
    /// Sidebar build: whether this was made as a private session with one teammate or as a room,
    /// and, for a session, whose. Kept through rename, restart, reopening and any change to who is
    /// in it. Nil in a conversation made before this build: `sidebarAgent` then reads it as before.
    var madeAs: ConversationKind?
    var sessionAgent: String?
    /// The teammate whose sessions this one is listed under in the sidebar, or nil for a room.
    var sidebarAgent: String? {
        switch madeAs {
        case .session: return sessionAgent ?? focusedAgent
        case .room: return nil
        case nil: return focusedAgent
        }
    }
    mutating func markSession(with agent: String) { madeAs = .session; sessionAgent = agent }
    mutating func markRoom() { madeAs = .room; sessionAgent = nil }
    enum CodingKeys: String, CodingKey { case madeAs, sessionAgent, archiveRoomID, draftAskID, conversationRounds, rounds, id, projectID, archived, draftAttachments, unread, title, createdAt, updatedAt, draft, recipient, messages, identities, historyContext, memoryDeliveries, threadID, queuedText, queuedAttachments, focusedAgent, backgroundJobs, backgroundJobChains, teamSettings, teamOverrides, remoteParticipants, roomMembers, removedRoomMembers, openRouterMembers }
    init() {}
    mutating func recordRoomMembership(_ agent: String, included: Bool) {
        var removed = Set(removedRoomMembers ?? [])
        if included { removed.remove(agent) } else { removed.insert(agent) }
        removedRoomMembers = removed.isEmpty ? nil : removed.sorted()
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        projectID = try c.decodeIfPresent(UUID.self, forKey: .projectID)
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        archiveRoomID = try c.decodeIfPresent(UUID.self, forKey: .archiveRoomID)
        // An unknown kind (a later build's) reads as not recorded, never as a reason not to open.
        madeAs = (try? c.decodeIfPresent(ConversationKind.self, forKey: .madeAs)) ?? nil
        sessionAgent = (try? c.decodeIfPresent(String.self, forKey: .sessionAgent)) ?? nil
        draftAttachments = try c.decodeIfPresent([Attachment].self, forKey: .draftAttachments) ?? []
        unread = try c.decodeIfPresent(Bool.self, forKey: .unread) ?? false
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Team conversation"
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        draft = try c.decodeIfPresent(String.self, forKey: .draft) ?? ""
        recipient = try c.decodeIfPresent(String.self, forKey: .recipient) ?? "team"
        messages = try c.decodeIfPresent([Message].self, forKey: .messages) ?? []
        identities = try c.decodeIfPresent([String: ProviderIdentity].self, forKey: .identities) ?? [:]
        historyContext = try c.decodeIfPresent([String: HistoryContextSnapshot].self, forKey: .historyContext)
        memoryDeliveries = try c.decodeIfPresent([MemoryDelivery].self, forKey: .memoryDeliveries)
        queuedText = try c.decodeIfPresent(String.self, forKey: .queuedText)
        queuedAttachments = try c.decodeIfPresent([Attachment].self, forKey: .queuedAttachments)
        draftAskID = (try? c.decodeIfPresent(UUID.self, forKey: .draftAskID)) ?? nil
        roomMembers = try c.decodeIfPresent([String].self, forKey: .roomMembers)
        removedRoomMembers = try c.decodeIfPresent([String].self, forKey: .removedRoomMembers)
        focusedAgent = try c.decodeIfPresent(String.self, forKey: .focusedAgent)
        remoteParticipants = (try? c.decodeIfPresent([String].self, forKey: .remoteParticipants)) ?? nil
        // An unreadable membership shares nothing: the teammate is simply not in the room.
        openRouterMembers = (try? c.decodeIfPresent([OpenRouterRoomMember].self, forKey: .openRouterMembers)) ?? nil
        // Cards are a view of the host's work: an unreadable card must never keep
        // the library from opening.
        backgroundJobs = (try? c.decodeIfPresent([BackgroundJobCard].self, forKey: .backgroundJobs)) ?? nil
        backgroundJobChains = try c.decodeIfPresent([String: BackgroundJobChain].self, forKey: .backgroundJobChains)
        // Same rule: an unreadable setting falls back to defaults, never blocks the library.
        teamSettings = (try? c.decodeIfPresent([String: RoomTeammateSetting].self, forKey: .teamSettings)) ?? nil
        teamOverrides = (try? c.decodeIfPresent([String: RoomTeammateSetting].self, forKey: .teamOverrides)) ?? nil
        conversationRounds = try? c.decodeIfPresent(Int.self, forKey: .conversationRounds)
        rounds = try? c.decodeIfPresent(ConversationRounds.self, forKey: .rounds)
        if rounds?.roomID != id { rounds = nil }
        if identities["codex"] == nil, let old = try c.decodeIfPresent(String.self, forKey: .threadID) {
            identities["codex"] = ProviderIdentity(id: old, started: messages.contains { $0.author == "Codex" && !$0.text.isEmpty })
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(archived, forKey: .archived); try c.encode(draftAttachments, forKey: .draftAttachments)
        try c.encodeIfPresent(projectID, forKey: .projectID); try c.encode(unread, forKey: .unread)
        try c.encode(title, forKey: .title); try c.encode(createdAt, forKey: .createdAt); try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(id, forKey: .id); try c.encode(draft, forKey: .draft); try c.encode(recipient, forKey: .recipient)
        try c.encode(messages, forKey: .messages); try c.encode(identities, forKey: .identities)
        try c.encodeIfPresent(historyContext, forKey: .historyContext)
        try c.encodeIfPresent(memoryDeliveries, forKey: .memoryDeliveries)
        try c.encodeIfPresent(queuedText, forKey: .queuedText); try c.encodeIfPresent(queuedAttachments, forKey: .queuedAttachments)
        try c.encodeIfPresent(draftAskID, forKey: .draftAskID)
        try c.encodeIfPresent(roomMembers, forKey: .roomMembers)
        try c.encodeIfPresent(removedRoomMembers, forKey: .removedRoomMembers)
        try c.encodeIfPresent(focusedAgent, forKey: .focusedAgent)
        try c.encodeIfPresent(remoteParticipants, forKey: .remoteParticipants)
        try c.encodeIfPresent(openRouterMembers, forKey: .openRouterMembers)
        try c.encodeIfPresent(teamSettings, forKey: .teamSettings)
        try c.encodeIfPresent(teamOverrides, forKey: .teamOverrides)
        try c.encodeIfPresent(conversationRounds, forKey: .conversationRounds)
        try c.encodeIfPresent(rounds, forKey: .rounds)
        try c.encodeIfPresent(backgroundJobs, forKey: .backgroundJobs)
        try c.encodeIfPresent(backgroundJobChains, forKey: .backgroundJobChains)
        try c.encodeIfPresent(archiveRoomID, forKey: .archiveRoomID)
        try c.encodeIfPresent(madeAs, forKey: .madeAs)
        try c.encodeIfPresent(sessionAgent, forKey: .sessionAgent)
    }
}
/// Sidebar build: what a conversation was made as. A session is listed under its teammate in
/// Agents & Rooms; a room under Collaboration Rooms, however many teammates are in either.
enum ConversationKind: String, Codable { case session, room }
func limitedUTF16(_ text: String, to limit: Int) -> String {
    var used = 0
    return String(text.prefix { character in
        let size = String(character).utf16.count
        guard used + size <= limit else { return false }
        used += size; return true
    })
}
struct ProjectFolder: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var path: String
    var bookmark: Data
    var builderAllowed: Bool?
    /// Explicit read consent for a location. Legacy grants retain their existing policy.
    var readOnlyLocation: ProjectLocation?
    var hasLegacyDeletionExemption: Bool { readOnlyLocation == nil }
}
struct ProjectAccessVerification: Codable, Equatable {
    var folder: ProjectFolder
    var operation: String
    var verifiedAt: Date
    var detail: String
    var description: String {
        let kind = operation == "read" ? "file read" : operation == "list" ? "listing" : operation
        return "Last verified \(kind) · \(verifiedAt.formatted(date: .abbreviated, time: .shortened)) · historical evidence; current access not checked" + (detail.isEmpty ? "" : " · " + detail)
    }
}
struct Project: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = "New Project"
    var icon = "spider"
    var color = "violet"
    var participants = ["eve", "claude", "codex"]
    var expanded = true
    var destination: ProjectLocation?
    var folderPath: String?
    var folderBookmark: Data?
    var folders: [ProjectFolder]?
    var brief: String?
    var trustedStaging: Bool?
    var replyOrder: String?
    var accessVerifications: [String: ProjectAccessVerification]?
    /// Saved team notes delivered to every agent each turn (see TeamMemory).
    var memory: [MemoryNote]?
    /// Alexandria pages for this Project (see Alexandria.swift). Shared, never private.
    var library: [LibraryPage]?
    /// Teammates' proposed note replacements waiting for the user's Confirm, Edit or Reject in
    /// Settings › Memory (MemoryReplacement). Until then the old notes stay current.
    var memoryProposals: [MemoryReplacementProposal]?
    /// Set only on the placeholder Project a brand-new library creates for itself. Cleared
    /// the moment the person edits it, so only Silkwire's own untouched placeholder can be
    /// hidden or retired; a Project the person made, whatever its name, never can.
    var autoPlaceholder: Bool?
    /// Internal container for chats started without a project. Never infer this from a user-entered name.
    var folderFreeChats: Bool?
    /// When the user forgot notes, and which rooms each Forget reaches. Dates and room IDs only:
    /// never the forgotten words (MemoryProvenance).
    var memoryForgets: [MemoryForget]?
    /// Teammates who stay in their rooms but receive no new messages from this Project until
    /// ticked again. Rooms and history are kept. Nil means nobody has been unticked that way.
    var silenced: [String]?
    /// OpenRouter teammates ticked in Participants. They stay out of `participants`, which is
    /// host teammates only: saving that list rejects anyone who is not one, and ticking here
    /// grants no host ability.
    var guestParticipants: [String]?
    /// memory-part1: this Project's ONE decisions page, by page ID, never by title (DecisionsPage).
    /// Nil until a page is adopted or the user chooses one.
    var decisionsPageID: UUID?
    /// memory-part2: Silkwire's questions to the user about decisions that conflict, one per conflict,
    /// kept after they are answered so none is ever asked again (DecisionConflicts).
    var memoryQuestions: [MemoryQuestion]?
    var connectedFolders: [ProjectFolder] {
        if let folders { return folders }
        if let path = folderPath, let bookmark = folderBookmark { return [ProjectFolder(id: id, name: "Project files", path: path, bookmark: bookmark)] }
        return []
    }
}
enum MemoryClaim: String, Codable, CaseIterable, Identifiable {
    case jasonDecision, agentProposal, estimate, unclassified
    var id: String { rawValue }
    var label: String {
        switch self {
        // Stored as jasonDecision for compatibility; shown and sent neutrally (2b19f18 first-run rules).
        case .jasonDecision: return "User's decision"
        case .agentProposal: return "Agent proposal"
        case .estimate: return "Estimate"
        case .unclassified: return "Unclassified note"
        }
    }
}
struct MemoryNote: Codable, Identifiable, Equatable {
    var id = UUID()
    var kind: String
    var text: String
    var author: String
    var createdAt = Date()
    /// When this note stopped being current. It stays as history and is no longer delivered.
    var outdatedAt: Date? = nil
    /// The note that took its place, when there is one.
    var replacedBy: UUID? = nil
    /// The exact text Silkwire added to the note's page, so Put back removes only that.
    var outdatedBlock: String? = nil
    /// Only the user's correction form can set jasonDecision. Legacy kinds do not imply it.
    var claim: MemoryClaim? = nil
    var corrects: UUID? = nil
    /// Set when the note was saved in a one-on-one conversation: it travels only with that
    /// conversation's own requests and never gets an Alexandria page, so no other room, teammate
    /// briefing or search can reach it. Notes saved before this field existed stay shared.
    var privateRoom: UUID? = nil
    /// Which app a rule is about, when that was settled as it was saved or confirmed (MemoryReplacement).
    /// nil: only the note's own words can name it, and naming neither or both apps leaves it unclear.
    var appliesTo: MemoryScope? = nil
    /// The message where the user said this, for a note that records the user's newer decision.
    var citation: MessageCitation? = nil
    /// Set on an older note a teammate marked "replaced by" a newer one. The user can undo it.
    var replacement: MemoryReplacementRecord? = nil
    /// memory-part2: not current while Silkwire's one question about it waits for the user's answer
    /// (DecisionConflicts). Sent labeled, never as current. Nil for every current note.
    var pending: MemoryPending? = nil
    /// memory-part2: the earlier note its saver said it replaces (REMEMBER "replaces"). Only the
    /// user's yes retires that note.
    var replacesNamed: UUID? = nil
    var statement: MemoryClaim { claim ?? (kind == "proposal" ? .agentProposal : kind == "estimate" ? .estimate : .unclassified) }
    /// The statement as shown and sent. A confirmed replacement in a teammate's words is never
    /// called the user's decision: only the user's own words are.
    var statementLabel: String { citation != nil && claim != .jasonDecision ? MemoryReplacement.teammateWordingLabel : statement.label }
    var isOutdated: Bool { outdatedAt != nil }
    var isPrivate: Bool { privateRoom != nil }
    /// Whether a request from `room` may carry this note: every shared note, plus that room's own private ones.
    func visible(in room: UUID?) -> Bool { privateRoom == nil || privateRoom == room }
}
func validFolderGrant(_ project: Project) -> Bool {
    guard (project.brief?.utf16.count ?? 0) <= 2000 else { return false }
    if project.folders == nil, (project.folderPath == nil) != (project.folderBookmark == nil) { return false }
    let folders = project.connectedFolders
    return folders.count <= 8 && Set(folders.map(\.id)).count == folders.count && Set(folders.map(\.path)).count == folders.count && folders.allSatisfy { folder in
        folder.path.hasPrefix("/") && folder.path != "/" && folder.path.count <= 4096 && !folder.bookmark.isEmpty && (folder.readOnlyLocation == nil || folder.readOnlyLocation?.path == folder.path) && !folder.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && folder.name.utf16.count <= 80
    }
}
struct WorkspacePreferences: Codable, Equatable {
    var projectsHome: ProjectLocation?
    var folioStarts: [UUID: FolioStart]?
    var completionChime = true
    var grok = GrokTeammatePreferences()
    /// A fresh library's local seat before anyone names it (Jason, Nov 16): "OpenClaw" is the app
    /// it runs on, not its name. Saved names, migrated "Eve" and older authors are untouched.
    var localOpenClawDisplayName = "Your teammate"
    var localOpenClawAuthorAliases: [String] = []
    var sidebarVisible = true
    var reduceMotion = false
    var autoScrollReplies = true
    var textCompletion = true
    var automaticCorrection = false
    /// Return sends the message and Shift+Return adds a line (Jason, Nov 13). Off by
    /// default: Return adds a line and Command+Return sends.
    var returnSends = false
    /// After Send, hold your message at the top while replies arrive (ReplyScroll).
    var startRepliesAtPrompt = true
    /// Real conversation (open floor): everyone in a room replies at once. Off by default.
    var openFloor = false
    /// After an open-floor round, teammates may respond to each other once (OpenFloor chime-in).
    var chimeIn = true
    /// On the open floor, teammates answer in turn and read earlier replies first.
    var readFirst = true
    /// "Allow multiple rooms to work simultaneously": a room can be left while its replies are
    /// still coming in, and other rooms keep working. On for a new library (Beta 16 polish). A
    /// saved library without the key predates the setting and stays off (`init(from:)`); one that
    /// saved it keeps its own choice.
    var backgroundRoom = true
    /// The setting's name in Settings › General (Beta 16 polish).
    static let multipleRoomsTitle = "Allow multiple rooms to work simultaneously"
    var conversationRounds = 2
    /// App defaults for model, effort and speed, by teammate (Settings › Teammates). A nil field
    /// means the provider's own default. Rooms follow these unless they override that setting.
    var openRouterSeats: [OpenRouterSeat]?
    var teammateDefaults: [String: RoomTeammateSetting]?
    /// Latest replyModel per teammate seat (from Message.replyModel on a completed reply).
    /// Teammates overview shows "Last reply: …" from this; the message still holds the record.
    var lastReplyModels: [String: String]?
    /// Claude's and Codex's own names (Settings › Teammates). Missing: never renamed.
    var seatNames: [String: SeatNamePreference]?
    /// Only explicitly saved site lists grant web inspection. New libraries and legacy
    /// libraries without a saved list fail closed; explicit lists retain their exact values.
    var webInspectionSites: [String] = []
    /// Nil means this library has no per-teammate web levels yet (see AgentWebLevel.migrated).
    /// An empty map is a saved choice: every teammate not listed is Off.
    var agentWebLevels: [String: String]? = nil
    /// tools-for-every-seat-1: OpenRouter and remote teammates' Project-file and build switches.
    /// Missing or unreadable: every one Off.
    var guestSeatTools: [String: GuestSeatTools]? = nil
    /// What the person chose Always Allow for (AlwaysAllow.swift). Missing or unreadable: nothing.
    var alwaysAllowed: [AlwaysAllowed]? = nil
    /// providers-1: built-in teammates (Claude, Codex) the person added from setup or Teammates
    /// before any Project has them. Missing or unreadable: none (older libraries count a teammate as
    /// added from their Projects and history; see `ConversationStore.isTeammateAdded`).
    var addedTeammates: [String]? = nil
    /// Names (trimmed, lowercased) that more than one teammate answered to at once in this library
    /// (teammate-names-1, round 3). An older question from one of them is never answered
    /// automatically, even after a rename or removal. Missing: none seen yet.
    var sharedTeammateNames: [String]? = nil
    static let legacyWebInspectionSites: [String] = []
    enum CodingKeys: String, CodingKey { case projectsHome, folioStarts, openRouterSeats, sharedTeammateNames, webInspectionSites, agentWebLevels, guestSeatTools, alwaysAllowed, addedTeammates, teammateDefaults, lastReplyModels, seatNames, grok, conversationRounds, localOpenClawDisplayName, localOpenClawAuthorAliases, completionChime, sidebarVisible, reduceMotion, autoScrollReplies, textCompletion, automaticCorrection, returnSends, startRepliesAtPrompt, openFloor, chimeIn, readFirst, backgroundRoom }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectsHome = try c.decodeIfPresent(ProjectLocation.self, forKey: .projectsHome)
        folioStarts = try c.decodeIfPresent([UUID: FolioStart].self, forKey: .folioStarts)
        openRouterSeats = try c.decodeIfPresent([OpenRouterSeat].self, forKey: .openRouterSeats)
        grok = try c.decodeIfPresent(GrokTeammatePreferences.self, forKey: .grok) ?? GrokTeammatePreferences()
        // Missing means this library predates the setting. Keep its original seat identity.
        localOpenClawDisplayName = try c.decodeIfPresent(String.self, forKey: .localOpenClawDisplayName) ?? "Eve"
        localOpenClawAuthorAliases = try c.decodeIfPresent([String].self, forKey: .localOpenClawAuthorAliases) ?? []
        completionChime = try c.decodeIfPresent(Bool.self, forKey: .completionChime) ?? true
        sidebarVisible = try c.decodeIfPresent(Bool.self, forKey: .sidebarVisible) ?? true
        reduceMotion = try c.decodeIfPresent(Bool.self, forKey: .reduceMotion) ?? false
        autoScrollReplies = try c.decodeIfPresent(Bool.self, forKey: .autoScrollReplies) ?? true
        textCompletion = try c.decodeIfPresent(Bool.self, forKey: .textCompletion) ?? true
        automaticCorrection = try c.decodeIfPresent(Bool.self, forKey: .automaticCorrection) ?? false
        returnSends = try c.decodeIfPresent(Bool.self, forKey: .returnSends) ?? false
        startRepliesAtPrompt = try c.decodeIfPresent(Bool.self, forKey: .startRepliesAtPrompt) ?? true
        openFloor = try c.decodeIfPresent(Bool.self, forKey: .openFloor) ?? false
        chimeIn = try c.decodeIfPresent(Bool.self, forKey: .chimeIn) ?? true
        readFirst = try c.decodeIfPresent(Bool.self, forKey: .readFirst) ?? true
        backgroundRoom = try c.decodeIfPresent(Bool.self, forKey: .backgroundRoom) ?? false
        conversationRounds = ConversationRounds.setting(try? c.decodeIfPresent(Int.self, forKey: .conversationRounds))
        // An unreadable default falls back to the provider's default; it never blocks the library.
        teammateDefaults = (try? c.decodeIfPresent([String: RoomTeammateSetting].self, forKey: .teammateDefaults)) ?? nil
        lastReplyModels = (try? c.decodeIfPresent([String: String].self, forKey: .lastReplyModels)) ?? nil
        seatNames = (try? c.decodeIfPresent([String: SeatNamePreference].self, forKey: .seatNames)) ?? nil
        // Missing or unreadable: no site (web off). A readable explicit list is preserved unchanged.
        webInspectionSites = c.contains(.webInspectionSites) ? ((try? c.decode([String].self, forKey: .webInspectionSites)) ?? []) : Self.legacyWebInspectionSites
        // Missing: legacy, migrated on open. Present but unreadable: nobody is granted web.
        if c.contains(.agentWebLevels) { agentWebLevels = (try? c.decode([String: String].self, forKey: .agentWebLevels)) ?? [:] }
        guestSeatTools = (try? c.decodeIfPresent([String: GuestSeatTools].self, forKey: .guestSeatTools)) ?? nil
        sharedTeammateNames = (try? c.decodeIfPresent([String].self, forKey: .sharedTeammateNames)) ?? nil
        alwaysAllowed = (try? c.decodeIfPresent([AlwaysAllowed].self, forKey: .alwaysAllowed)) ?? nil
        addedTeammates = (try? c.decodeIfPresent([String].self, forKey: .addedTeammates)) ?? nil
    }
}
struct ConversationWorkspace: Codable {
    static let currentFormat = 5
    var version = Self.currentFormat
    var environment: String?
    var activeID: UUID
    var conversations: [Conversation]
    var projects: [Project] = []
    var preferences = WorkspacePreferences()
    enum CodingKeys: String, CodingKey { case version, environment, activeID, conversations, projects, preferences }
    init(activeID: UUID, conversations: [Conversation], projects: [Project] = [], preferences: WorkspacePreferences = WorkspacePreferences()) {
        self.activeID = activeID; self.conversations = conversations; self.projects = projects; self.preferences = preferences
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        environment = try c.decodeIfPresent(String.self, forKey: .environment)
        activeID = try c.decode(UUID.self, forKey: .activeID)
        conversations = try c.decode([Conversation].self, forKey: .conversations)
        // Only the older format may omit Projects. Missing version-2 data is corrupt, not a new library.
        projects = version == 1 ? [] : try c.decode([Project].self, forKey: .projects)
        if version == 1 {
            var legacyPreferences = WorkspacePreferences()
            legacyPreferences.localOpenClawDisplayName = "Eve"
            legacyPreferences.backgroundRoom = false
            legacyPreferences.webInspectionSites = WorkspacePreferences.legacyWebInspectionSites
            preferences = try c.decodeIfPresent(WorkspacePreferences.self, forKey: .preferences) ?? legacyPreferences
        } else {
            preferences = try c.decode(WorkspacePreferences.self, forKey: .preferences)
        }
    }
    func validate() throws {
        guard [1, 2, 3, 4, 5].contains(version), !conversations.isEmpty,
              Set(conversations.map(\.id)).count == conversations.count,
              conversations.contains(where: { $0.id == activeID }) else { throw invalid() }
        if version >= 2 {
            guard !projects.isEmpty, Set(projects.map(\.id)).count == projects.count,
                  projects.allSatisfy({ (!$0.participants.contains("grok") || preferences.grok.created) && validFolderGrant($0) && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.participants.isEmpty && Set($0.participants).count == $0.participants.count && $0.participants.allSatisfy { (knownLocalAgents + RemoteOpenClawCatalog.records.map(\.agent)).contains($0) } }),
                  conversations.allSatisfy({ room in projects.contains { $0.id == room.projectID } }) else { throw invalid() }
        }
    }
    private func invalid() -> NSError { NSError(domain: "Silkwire", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid or unsupported Project library."]) }
}
extension Conversation {
    func matches(_ query: String) -> Bool {
        query.isEmpty || title.localizedStandardContains(query) || messages.contains { $0.text.localizedStandardContains(query) }
    }
    var markdown: String {
        var lines = ["# \(title)", "", "Exported from Silkwire · \(Date().formatted(date: .abbreviated, time: .shortened))", ""]
        for message in messages {
            lines += ["## \(message.author) · \(message.state)", ""]
            if let date = message.createdAt { lines += [date.formatted(date: .abbreviated, time: .shortened), ""] }
            lines += [message.text, ""]
            for attachment in message.attachments ?? [] { lines += ["Attachment: \(attachment.name) (\(attachment.mimeType))", ""] }
            if let detail = message.detail, !detail.isEmpty { lines += ["> \(detail)", ""] }
        }
        return lines.joined(separator: "\n")
    }
}
struct Seat {
    var state = "disconnected"
    var message = "Not connected"
    var model = ""
    var active = false
    var activity = ""
    var startedAt: Date?
    var lastEventAt: Date?
}
let knownLocalAgents = ["eve", "claude", "codex", "grok"]
var agents: [String] { ["eve", "claude", "codex"] + (GrokSeat.current.created ? ["grok"] : []) + RemoteOpenClawCatalog.records.map(\.agent) }
var names: [String: String] { ["eve": LocalOpenClawSeat.displayName, "claude": SeatNames.name("claude"), "codex": SeatNames.name("codex"), "grok": GrokSeat.current.name].merging(Dictionary(uniqueKeysWithValues: RemoteOpenClawCatalog.records.map { ($0.agent, $0.name) })) { _, new in new }.merging(OpenRouterSeats.names) { old, _ in old } }
/// Every teammate a room can seat: `agents` plus the library's OpenRouter teammates, who are
/// text only (openrouter-citizens). Code that grants or lists host abilities keeps using `agents`.
var roomAgents: [String] { agents + OpenRouterSeats.agents }
