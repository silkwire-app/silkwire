import Foundation

/// limits-1: Silkwire's own limits on one Grok reply. Reaching any of them ends that reply
/// with its text kept; Grok stays connected and answers the next message without Reconnect.
enum GrokLimits {
    /// Reply text in one reply (was 160,000 bytes). The helper's protocol line limit is the same.
    static let replyBytes = 1_048_576
    /// A reply ends after this long with no progress (reply text, a non-empty thought, compaction).
    static let idleSeconds: Double = 20 * 60
    /// And never runs longer than this (was a flat 15 minutes).
    static let turnSeconds = 60 * 60
}
