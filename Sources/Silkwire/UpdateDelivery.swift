import Foundation

// Update window 1: the one seam between the Update window and real delivery. Outside Codex owns
// the real implementation (install, backup, restart, recovery). The window only:
//   - hands over the exact VerifiedRelease the person saw (never "latest"),
//   - shows the events it gets back,
//   - lists the rollback points delivery vouches for,
//   - after a restart, reads delivery's report and compares it with what is actually running.
// See handoffs/cc2/update-window-1/DELIVERY-CONTRACT.md.

/// A step of an update, in order. Titles and weights come from StagingUpdateProgress.Step.
typealias UpdateStep = StagingUpdateProgress.Step

/// What delivery tells the window while it works.
enum UpdateDeliveryEvent: Equatable, Sendable {
    /// Waiting for running work to finish. `task` names it, e.g. "Codex: Fix the sidebar".
    case waiting(task: String)
    /// Now on `step`. `fraction` (0…1) only when delivery really counts it; nil means unmeasured.
    /// `detail` is an optional plain line under the step bar ("1,204 of 3,310 files · 2.1 of 5.8 GB").
    case step(UpdateStep, fraction: Double?, detail: String?)
}

/// A backup delivery can roll back to. Only verified app-AND-library backups belong here.
struct UpdateRollbackPoint: Equatable, Sendable, Identifiable {
    var id: String
    /// Date-based version of the app in the backup.
    var version: String
    var savedAt: Date
    /// Delivery checked both the app and the library copy after making it.
    var appAndLibraryVerified: Bool
}

/// Delivery's own account of the last update, read once after the restart.
struct UpdateRestartReport: Equatable, Sendable {
    enum Backup: Equatable, Sendable {
        case verified(savedAt: Date)
        case failed(String)
        case notMade
    }
    /// The release that was installed: its checksum and version, as handed over.
    var bundleTreeSHA256: String
    var version: String
    var backup: Backup
}

/// The interface Outside Codex implements. Every method may be called from the main actor.
@MainActor protocol UpdateDelivery: AnyObject {
    /// True for anything that doesn't really install. The window then labels progress "Simulated".
    var isSimulated: Bool { get }
    /// Install exactly `release`. Must check that the bytes it installs have
    /// `release.bundleTreeSHA256` and refuse otherwise; must never pick a different build.
    /// Returns when the app is about to quit for the restart (real) or when done (simulated).
    /// Throws with a plain sentence when nothing was installed.
    func install(_ release: VerifiedRelease, events: @escaping @MainActor (UpdateDeliveryEvent) -> Void) async throws
    /// Verified app-and-library backups, newest first.
    func rollbackPoints() async throws -> [UpdateRollbackPoint]
    func rollBack(to point: UpdateRollbackPoint, events: @escaping @MainActor (UpdateDeliveryEvent) -> Void) async throws
    /// The report from the update that led to this launch, once; nil if there was none.
    func takeRestartReport() -> UpdateRestartReport?
}

/// A stand-in delivery for tests and screenshots. Never installs anything; every event it sends
/// is shown as simulated progress.
@MainActor final class FakeUpdateDelivery: UpdateDelivery {
    let isSimulated = true
    /// Every release it was asked to install, in order.
    private(set) var installed: [VerifiedRelease] = []
    var script: [UpdateDeliveryEvent] = [
        .waiting(task: "Codex: Fix the sidebar"),
        .step(.closing, fraction: nil, detail: nil),
        .step(.checking, fraction: 0.4, detail: "1,204 of 3,310 files"),
        .step(.backingUp, fraction: 0.7, detail: nil),
        .step(.verifying, fraction: nil, detail: nil),
        .step(.installing, fraction: 1, detail: nil),
        .step(.reopening, fraction: nil, detail: nil),
    ]
    var pause: Duration = .milliseconds(5)
    var failure: String?
    var points: [UpdateRollbackPoint] = []
    var report: UpdateRestartReport?
    init() {}
    func install(_ release: VerifiedRelease, events: @escaping @MainActor (UpdateDeliveryEvent) -> Void) async throws {
        installed.append(release)
        for event in script { events(event); try? await Task.sleep(for: pause) }
        if let failure { throw nativeFailure(failure) }
    }
    func rollbackPoints() async throws -> [UpdateRollbackPoint] { points }
    func rollBack(to point: UpdateRollbackPoint, events: @escaping @MainActor (UpdateDeliveryEvent) -> Void) async throws {
        for event in script.dropFirst() { events(event); try? await Task.sleep(for: pause) }
    }
    func takeRestartReport() -> UpdateRestartReport? { defer { report = nil }; return report }
}
