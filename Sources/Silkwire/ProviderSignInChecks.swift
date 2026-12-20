import Foundation

/// One provider sign-in check (for Claude, `claude auth status`) in flight per account and
/// provider configuration. Rooms that connect or recover at the same moment with the same
/// executable, working directory and environment wait on one check instead of starting
/// one each. A room whose account or configuration differs in any of those gets its own
/// check. Nothing is shared globally, and nothing is cached: a check that has finished is
/// never reused by a later request.
///
/// Each attempt has its own limit, with at most one retry, and only after a timeout. A
/// timeout is reported as `.timedOut`, never as a result, so a slow check can't be read
/// as "signed out".
///
/// A room that stops waiting (Stop, close, a newer reconnect, its own connect deadline)
/// leaves only itself. The check keeps running while any other room still waits, and is
/// cancelled only when nobody does.
@MainActor final class ProviderSignInChecks {
    enum Outcome {
        case result(NativeProcessResult)
        case timedOut(attempts: Int, seconds: Double)
        case failed(String)
        case cancelled
    }
    struct Policy: Equatable {
        /// Limit for one attempt (the old single check had 10 s).
        var attemptSeconds: Double
        /// Retries after a timeout. Clamped to 0...1: never more than one.
        var retries: Int
        /// Two 15 s attempts (with each one's stop grace) stay inside the room's 40 s
        /// connect and recovery deadlines, which then remain the outer bound.
        static let claude = Policy(attemptSeconds: 15, retries: 1)
        var attempts: Int { 1 + max(0, min(1, retries)) }
    }
    typealias Attempt = @MainActor (_ seconds: Double) async throws -> NativeProcessResult
    /// Reported once for every attempt that timed out (diagnostics only).
    struct TimedOutAttempt {
        let attempt: Int
        let attempts: Int
        let seconds: Double
        let rooms: [String]
        let willRetry: Bool
    }

    static let shared = ProviderSignInChecks()
    var onAttemptTimedOut: ((TimedOutAttempt) -> Void)?
    /// Attempts actually started (tests read this).
    private(set) var attemptsStarted = 0

    /// Why a caller waits, so a check can be attributed (diagnostics and tests).
    enum Purpose: String { case connect, send, inspection }
    /// One shared check, from start to finish: who waited on it and when it ran. Bounded:
    /// the newest `historyLimit` checks, at most `waiterLimit` waiters each. No key text or
    /// launch environment is kept, only `keyTag`.
    struct FlightRecord {
        let number: Int
        /// Same tag for the same account and configuration within this app run; nothing
        /// else. A salted 64-bit hash: fixed size, and not comparable across runs.
        let keyTag: String
        let started: Date
        var ended: Date?
        var waiters: [(room: String, purpose: Purpose)] = []
        /// Waiters beyond `waiterLimit`, counted but not recorded.
        var waitersNotRecorded = 0
        var attempts = 0
        var outcome = "running"
    }
    static let historyLimit = 64, waiterLimit = 32
    private(set) var history: [FlightRecord] = []
    private var flightNumber = 0
    /// Per-run salt for `keyTag`, so a tag can't be matched against a guessed environment
    /// or against another run.
    nonisolated private static let tagSalt = UInt64.random(in: UInt64.min...UInt64.max)
    nonisolated static func tag(_ key: String) -> String {
        var hasher = Hasher(); hasher.combine(tagSalt); hasher.combine(key)
        let value = UInt64(bitPattern: Int64(hasher.finalize()))
        let hex = String(value, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }
    /// Raw keys held right now: only for checks still in flight (diagnostics and tests).
    var retainedKeyCount: Int { Set(flights.keys).union(waiterKeys.values).count }

    private final class Waiter {
        let id: UUID, room: String
        let continuation: CheckedContinuation<Outcome, Never>
        init(id: UUID, room: String, continuation: CheckedContinuation<Outcome, Never>) { self.id = id; self.room = room; self.continuation = continuation }
    }
    private final class Flight {
        var waiters: [Waiter] = []
        var task: Task<Void, Never>?
        var number = 0
    }
    private var flights: [String: Flight] = [:]
    private var waiterKeys: [UUID: String] = [:]
    private func updateRecord(_ number: Int, _ change: (inout FlightRecord) -> Void) {
        guard let index = history.lastIndex(where: { $0.number == number }) else { return }
        change(&history[index])
    }

    /// What decides who may share: the provider, its executable, its working directory and
    /// its whole launch environment (HOME and any account or config variables included).
    /// Kept in memory only; never logged.
    nonisolated static func key(provider: String, executable: String, directory: URL, environment: [String: String]) -> String {
        ([provider, executable, directory.standardizedFileURL.path] + environment.keys.sorted().map { $0 + "=" + (environment[$0] ?? "") }).joined(separator: "\u{1F}")
    }
    func isInFlight(_ key: String) -> Bool { flights[key] != nil }
    func waiterCount(_ key: String) -> Int { flights[key]?.waiters.count ?? 0 }

    /// Waits for the check for `key`, starting one if none is in flight. `attempt` runs one
    /// check with the given limit. It must capture only launch values, never a room or
    /// transport, because it keeps running for the other rooms after its starter leaves.
    func check(key: String, room: String, waiter: UUID, purpose: Purpose = .connect, policy: Policy, attempt: @escaping Attempt) async -> Outcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
                let flight: Flight
                if let existing = flights[key] { flight = existing }
                else {
                    flight = Flight(); flights[key] = flight
                    flightNumber += 1; flight.number = flightNumber
                    history.append(FlightRecord(number: flight.number, keyTag: Self.tag(key), started: Date()))
                    if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
                    flight.task = Task { [weak self] in await self?.run(key: key, flight: flight, policy: policy, attempt: attempt) }
                }
                updateRecord(flight.number) { record in
                    if record.waiters.count < Self.waiterLimit { record.waiters.append((room, purpose)) } else { record.waitersNotRecorded += 1 }
                }
                flight.waiters.append(Waiter(id: waiter, room: room, continuation: continuation)); waiterKeys[waiter] = key
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(waiter: waiter) }
        }
    }

    /// This waiter stops waiting and gets `.cancelled` now. Everyone else keeps the check.
    func cancel(waiter: UUID) {
        guard let key = waiterKeys.removeValue(forKey: waiter), let flight = flights[key],
              let index = flight.waiters.firstIndex(where: { $0.id == waiter }) else { return }
        let leaving = flight.waiters.remove(at: index)
        leaving.continuation.resume(returning: .cancelled)
        if flight.waiters.isEmpty {
            flights[key] = nil
            flight.task?.cancel() // stops the running attempt's process
            updateRecord(flight.number) { $0.ended = Date(); $0.outcome = "cancelled" }
        }
    }

    private func run(key: String, flight: Flight, policy: Policy, attempt: Attempt) async {
        var outcome: Outcome = .cancelled
        let attempts = policy.attempts
        for index in 1...attempts {
            guard !Task.isCancelled, !flight.waiters.isEmpty else { outcome = .cancelled; break }
            attemptsStarted += 1; updateRecord(flight.number) { $0.attempts += 1 }
            do { outcome = .result(try await attempt(policy.attemptSeconds)); break }
            catch {
                if Task.isCancelled || error is CancellationError { outcome = .cancelled; break }
                guard NativeProcess.isTimeout(error) else { outcome = .failed(error.localizedDescription); break }
                outcome = .timedOut(attempts: index, seconds: policy.attemptSeconds)
                onAttemptTimedOut?(TimedOutAttempt(attempt: index, attempts: attempts, seconds: policy.attemptSeconds, rooms: flight.waiters.map(\.room), willRetry: index < attempts && !flight.waiters.isEmpty))
            }
        }
        if flights[key] === flight { flights[key] = nil }
        let label: String
        switch outcome { case .result: label = "answered"; case .timedOut: label = "timed out"; case .failed: label = "failed"; case .cancelled: label = "cancelled" }
        updateRecord(flight.number) { if $0.ended == nil { $0.ended = Date(); $0.outcome = label } }
        let waiters = flight.waiters; flight.waiters = []
        for waiter in waiters { waiterKeys[waiter.id] = nil; waiter.continuation.resume(returning: outcome) }
    }
}
