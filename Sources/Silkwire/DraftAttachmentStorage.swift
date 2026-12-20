import Foundation

/// Storage-only representation. Models and portable exports keep complete attachments;
/// room records keep metadata and verified references into their own media store.
enum DraftAttachmentStorage {
    static let fields = ["draftAttachments", "queuedAttachments"]
    static func attachments(in room: [String: Any]) throws -> [[String: Any]] {
        try fields.flatMap { try list(room[$0]) ?? [] }
    }
    private static func list(_ value: Any?) throws -> [[String: Any]]? {
        guard let value, !(value is NSNull) else { return nil }
        guard let list = value as? [[String: Any]] else { throw LibraryDatabase.Failure("A saved draft attachment list is unreadable.") }
        return list
    }
    private static func reference(_ item: [String: Any]) throws -> (String, Int)? {
        guard item["mediaSHA256"] != nil || item["mediaByteCount"] != nil else { return nil }
        guard let sha = item["mediaSHA256"] as? String, FolderMedia.isValidDigest(sha),
              let count = item["mediaByteCount"] as? Int, count >= 0, item["data"] == nil else {
            throw LibraryDatabase.Failure("A draft attachment reference is invalid.")
        }
        return (sha, count)
    }
    /// `pictures: .references` keeps each stored draft picture as its reference (checked to be
    /// present at its size); the app reads the bytes only when needed (pictures-lazy-1).
    static func restore(_ room: [String: Any], media: LibraryMedia, pictures: LibraryPictures = .bytes) throws -> [String: Any] {
        var result = room
        for field in fields {
            guard let items = try list(room[field]) else { continue }
            result[field] = try items.map { item -> [String: Any] in
                guard let (sha, count) = try reference(item) else { return item }
                if pictures == .references { try media.verifyPresent(sha, byteCount: count); return item }
                let bytes = try media.load(sha)
                guard bytes.count == count, FolderMedia.digest(bytes) == sha else {
                    throw LibraryDatabase.Failure("A draft attachment is damaged on disk.")
                }
                var restored = item
                restored.removeValue(forKey: "mediaSHA256"); restored.removeValue(forKey: "mediaByteCount")
                restored["data"] = bytes.base64EncodedString()
                return restored
            }
        }
        return result
    }
    static func store(_ room: [String: Any], media: LibraryMedia?) throws -> [String: Any] {
        var result = room
        for field in fields {
            guard let items = try list(room[field]), !items.isEmpty else { continue }
            guard let media else { throw LibraryDatabase.Failure("Draft attachments need this library's media store.") }
            result[field] = try items.map { item -> [String: Any] in
                let bytes: Data
                if let (sha, count) = try reference(item) {
                    // Already a reference into this store: a picture the app holds by reference was
                    // stored durably before it became one (pictures-lazy-1), so confirm the file is
                    // there at its size instead of reading and re-storing it on every room save.
                    try media.verifyPresent(sha, byteCount: count)
                    return item
                } else {
                    guard let encoded = item["data"] as? String, let data = Data(base64Encoded: encoded) else {
                        throw LibraryDatabase.Failure("A draft attachment has invalid bytes.")
                    }
                    bytes = data
                }
                // Bytes and their folder entries are durable before a manifest can name them.
                let sha = try media.store(bytes)
                guard sha == FolderMedia.digest(bytes) else { throw LibraryDatabase.Failure("A draft attachment was stored under a wrong name.") }
                var stored = item; stored.removeValue(forKey: "data")
                stored["mediaSHA256"] = sha; stored["mediaByteCount"] = bytes.count
                return stored
            }
        }
        return result
    }
    static func digests(in room: [String: Any]) throws -> Set<String> {
        Set(try attachments(in: room).compactMap { try reference($0)?.0 })
    }
    static func hasInlineBytes(_ room: [String: Any]) throws -> Bool {
        try attachments(in: room).contains { $0["data"] != nil }
    }
}
