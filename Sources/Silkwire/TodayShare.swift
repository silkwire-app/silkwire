import SwiftUI

/// The user's own line on today's shared team page. The "Share to Today…" message action that
/// used this was removed from message cards (Polish 3, Jason Nov 30); the store's save stays for
/// any later entry point (and its tests).
extension ConversationStore {
    /// The message action's save: nil when the line is on today's page.
    func shareToTodayResult(_ line: String, project projectID: UUID?) -> String? {
        switch shareToToday(line, project: projectID) {
        case .saved: return nil
        case .unchanged: return nil
        case .conflict: return "Someone added a line at the same moment. Try again."
        case .invalid(let message): return message
        }
    }
}
