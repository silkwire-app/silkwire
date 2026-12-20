import Foundation

/// Works out what changed since the last successful save, so a save can write only
/// those rows instead of re-encoding the whole library (the 2.2 s cost measured Nov 7).
///
/// Rules:
/// - `changes(in:)` never moves the baseline. Only `markWritten(_:)` does, after the
///   writer reports success, so a failed write is simply found again next time.
/// - Use it from one queue only (ConversationStore's persistence queue).
/// - Messages and attachments are compared by value. Nothing large is encoded unless it
///   changed: a room's other details are encoded without their attachments for comparison,
///   and the full room is encoded only when something in it differs.
/// - Room order is tracked as an ordered list of room IDs.
final class SaveChangeDetector {
    struct MessageChange: Equatable {
        var conversationID: UUID
        var position: Int
        var message: Message
    }
    struct MessageRemoval: Equatable, Hashable {
        var conversationID: UUID
        var messageID: UUID
    }
    struct Changes: Equatable {
        var messages: [MessageChange] = []
        var removedMessages: [MessageRemoval] = []
        /// Room data without its messages, already encoded (attachments included).
        var rooms: [UUID: Data] = [:]
        var removedRooms: [UUID] = []
        /// The full room order, present only when it changed.
        var roomOrder: [UUID]?
        /// Everything in the workspace except its rooms, already encoded. nil = unchanged.
        var workspace: Data?
        /// Comparison keys for changed rooms, kept so markWritten never re-encodes.
        fileprivate var roomKeys: [UUID: RoomKey] = [:]
        var isEmpty: Bool { messages.isEmpty && removedMessages.isEmpty && rooms.isEmpty && removedRooms.isEmpty && roomOrder == nil && workspace == nil }
        static func == (a: Changes, b: Changes) -> Bool {
            a.messages == b.messages && a.removedMessages == b.removedMessages && a.rooms == b.rooms
                && Set(a.removedRooms) == Set(b.removedRooms) && a.roomOrder == b.roomOrder && a.workspace == b.workspace
        }
    }
    /// What a room is compared by: its small details as bytes, its attachments by value.
    fileprivate struct RoomKey: Equatable {
        var details: Data
        var draftAttachments: [Attachment]
        var queuedAttachments: [Attachment]?
    }

    private struct Seen { var conversationID: UUID; var position: Int; var message: Message }
    private var seenMessages: [UUID: Seen] = [:]
    private var seenRooms: [UUID: RoomKey] = [:]
    private var seenOrder: [UUID]?
    private var seenWorkspace: Data?
    private let encoder: JSONEncoder
    /// `pictureReferences`: rooms are encoded with stored pictures as Media references, as the
    /// SQLite persister saves them (pictures-lazy-1). Without it every attachment is encoded
    /// with its full bytes, as before.
    init(pictureReferences: Bool = false) {
        encoder = JSONEncoder()
        // Stable bytes: the same value must always encode the same way.
        encoder.outputFormatting = [.sortedKeys]
        if pictureReferences { encoder.userInfo[.attachmentReferences] = true }
    }

    /// Forget everything, so the next save writes the whole library.
    func reset() { seenMessages = [:]; seenRooms = [:]; seenOrder = nil; seenWorkspace = nil }

    func changes(in workspace: ConversationWorkspace) throws -> Changes {
        var result = Changes()
        var presentMessages = Set<UUID>()
        var presentRooms = Set<UUID>()
        var order: [UUID] = []
        order.reserveCapacity(workspace.conversations.count)
        for conversation in workspace.conversations {
            presentRooms.insert(conversation.id)
            order.append(conversation.id)
            var details = conversation
            details.messages = []
            details.draftAttachments = []
            details.queuedAttachments = nil
            let key = RoomKey(details: try encoder.encode(details), draftAttachments: conversation.draftAttachments, queuedAttachments: conversation.queuedAttachments)
            if let seen = seenRooms[conversation.id], seen == key {
                // Equal, but the app may since hold a saved picture by reference instead of its
                // bytes: keep the reference so the baseline does not hold those bytes alive.
                if Self.storageDiffers(seen.draftAttachments, key.draftAttachments) || Self.storageDiffers(seen.queuedAttachments ?? [], key.queuedAttachments ?? []) { seenRooms[conversation.id] = key }
            } else {
                var shell = conversation
                shell.messages = []
                result.rooms[conversation.id] = try encoder.encode(shell)
                result.roomKeys[conversation.id] = key
            }
            for (position, message) in conversation.messages.enumerated() {
                presentMessages.insert(message.id)
                if let seen = seenMessages[message.id], seen.conversationID == conversation.id, seen.position == position, seen.message == message {
                    // Same content; take the copy that holds pictures by reference (see above).
                    if Self.storageDiffers(seen.message.attachments ?? [], message.attachments ?? []) { seenMessages[message.id]?.message = message }
                    continue
                }
                result.messages.append(MessageChange(conversationID: conversation.id, position: position, message: message))
            }
        }
        for (id, seen) in seenMessages where !presentMessages.contains(id) {
            result.removedMessages.append(MessageRemoval(conversationID: seen.conversationID, messageID: id))
        }
        result.removedRooms = seenRooms.keys.filter { !presentRooms.contains($0) }
        if order != seenOrder { result.roomOrder = order }
        var rest = workspace
        rest.conversations = []
        let restData = try encoder.encode(rest)
        if restData != seenWorkspace { result.workspace = restData }
        return result
    }

    /// True when equal attachment lists differ only in how their bytes are held.
    private static func storageDiffers(_ a: [Attachment], _ b: [Attachment]) -> Bool {
        zip(a, b).contains { $0.isStored != $1.isStored }
    }

    /// Records that a saved message now lives in another room and position while its saved
    /// content is unchanged (a refused stale copy whose newer row the writer relocated).
    func recordRelocation(of messageID: UUID, to conversationID: UUID, position: Int) {
        guard var seen = seenMessages[messageID] else { return }
        seen.conversationID = conversationID
        seen.position = position
        seenMessages[messageID] = seen
    }

    /// Call only after the writer has durably committed `changes`.
    func markWritten(_ changes: Changes) {
        for removal in changes.removedMessages where seenMessages[removal.messageID]?.conversationID == removal.conversationID {
            seenMessages[removal.messageID] = nil
        }
        for id in changes.removedRooms { seenRooms[id] = nil }
        for change in changes.messages {
            seenMessages[change.message.id] = Seen(conversationID: change.conversationID, position: change.position, message: change.message)
        }
        for (id, key) in changes.roomKeys { seenRooms[id] = key }
        if let order = changes.roomOrder { seenOrder = order }
        if let data = changes.workspace { seenWorkspace = data }
    }
}
