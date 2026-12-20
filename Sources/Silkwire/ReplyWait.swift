import Foundation

/// How long the room waits for a teammate's next message (eve-reply-wait-1).
///
/// Only time spent waiting for the teammate counts. The wait starts when the room sends a
/// prompt or a host result. Each piece of reply text restarts it, and it ends when that
/// message is complete. While the host runs the teammate's request (a command keeps its own
/// 900 s limit), no wait is running. Connection checks, reconnects and status lines never
/// restart it.
/// - At `noticeAfter` the room says "Still waiting for <name>". Stop stays available, and
///   nothing is disconnected, closed or resent.
/// - At `expireAfter` the attempt expires: it ends like Stop, and nothing is resent.
enum ReplyWait {
    static let noticeAfter: TimeInterval = 180
    static let expireAfter: TimeInterval = 900
    static func notice(_ name: String) -> String { "Still waiting for \(name)" }
    static func expired(_ name: String) -> String {
        "No message from \(name) for 15 minutes, so this attempt expired. Nothing was resent, and \(name)'s connection stays open. Retry when you're ready."
    }
}

/// A one-shot timer from a RoomClock. Cancelled timers never fire.
@MainActor final class RoomClockTimer {
    private(set) var cancelled = false
    var onCancel: (() -> Void)?
    func cancel() { guard !cancelled else { return }; cancelled = true; onCancel?(); onCancel = nil }
}

/// The room's time source for reply waits. The app uses the system clock; tests use
/// ManualRoomClock so 15 minutes pass in microseconds.
@MainActor protocol RoomClock: AnyObject {
    var now: TimeInterval { get }
    func schedule(after seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> RoomClockTimer
}

@MainActor final class SystemRoomClock: RoomClock {
    static let shared = SystemRoomClock()
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    func schedule(after seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> RoomClockTimer {
        let timer = RoomClockTimer()
        let task = Task { @MainActor [weak timer] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            guard !Task.isCancelled, let timer, !timer.cancelled else { return }
            timer.cancel(); fire()
        }
        timer.onCancel = { task.cancel() }
        return timer
    }
}

/// Test clock: time moves only when advanced, and due timers fire in time order.
@MainActor final class ManualRoomClock: RoomClock {
    private(set) var now: TimeInterval = 0
    private var due: [(at: TimeInterval, order: Int, timer: RoomClockTimer, fire: @MainActor () -> Void)] = []
    private var order = 0
    var pending: Int { due.filter { !$0.timer.cancelled }.count }
    func schedule(after seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> RoomClockTimer {
        let timer = RoomClockTimer(); order += 1
        due.append((now + max(0, seconds), order, timer, fire))
        return timer
    }
    /// Moves time forward, firing every timer that falls due on the way, at its own time.
    func advance(by seconds: TimeInterval) {
        let target = now + max(0, seconds)
        while true {
            due.removeAll { $0.timer.cancelled }
            guard let next = due.filter({ $0.at <= target }).min(by: { ($0.at, $0.order) < ($1.at, $1.order) }) else { break }
            due.removeAll { $0.timer === next.timer }
            now = next.at
            next.timer.cancel(); next.fire()
        }
        now = target
    }
}
