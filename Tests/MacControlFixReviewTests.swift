import Foundation
import AppKit

// Independent review of f423125. No real hardware, apps, screens or providers.
@MainActor private final class ReviewDriver: ComputerDriving {
    var backendName = "synthetic-review"
    var lastSyntheticEvent = Date.distantPast
    var clock: () -> Date = Date.init
    var afterEvents: (() -> Void)?
    func target(for request: ComputerRequest) -> ComputerTarget {
        ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Synthetic")
    }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot {
        ComputerScreenshot(png: Data([0x89, 0x50, 0x4e, 0x47]), frame: CGRect(x: 0, y: 0, width: 4, height: 4), scale: 1, backend: backendName)
    }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        guard shouldContinue() else { return ["interrupted": true] }
        lastSyntheticEvent = clock()
        afterEvents?()
        return ["performed": "synthetic step"]
    }
}
@MainActor private final class ReviewWorld {
    var now = Date()
    var hardware = Date.distantPast
    let driver = ReviewDriver()
    var center: ComputerControlCenter!
}
@main struct MacControlFixReviewTests {
    @MainActor static func main() async throws {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ text: String) {
            checks += 1
            if !value { failures += 1 }
            print((value ? "PASS: " : "FAIL: ") + text)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacControlReview-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try ComputerRequest.parse("<<COMPUTER {\"action\":\"click\",\"x\":40,\"y\":40}>>")!
        // Explicit invitation uses the same arbiter grace as Allow once. Inject the input
        // after a synthetic event but >0.5 s later, so the synthetic-event guard cannot
        // explain ignoring it. The unmonitored case is the idle fallback's stated job.
        for (name, delay, monitored, delta) in [
            ("monitored-key-during-grace", 0.75, true, Optional<Double>.none),
            ("unmonitored-key-during-grace", 0.75, false, Optional<Double>.none),
            ("unmonitored-key-after-grace", 2.0, false, Optional<Double>.none),
            ("deliberate-motion-during-grace", 0.75, true, Optional<Double>.some(40))
        ] {
            let w = ReviewWorld()
            w.center = ComputerControlCenter(root: root.appendingPathComponent(name), driver: w.driver, live: false, initialIdle: 3600,
                systemIdle: { [unowned w] in max(0, w.now.timeIntervalSince(max(w.hardware, w.driver.lastSyntheticEvent))) })
            w.center.clock = { [unowned w] in w.now }
            w.driver.clock = { [unowned w] in w.now }
            w.center.letThemDrive()
            w.driver.afterEvents = { [unowned w] in
                w.now = w.now.addingTimeInterval(delay)
                w.hardware = w.now
                if monitored { w.center.humanInput(pointerDelta: delta) }
            }
            let result = await w.center.perform(request, agent: "codex", conversationID: "review-room", projectRoots: [], progress: { _ in }).result
            check(result["interrupted"] as? Bool == true, name + ": deliberate human input interrupts the action")
            check(result["screenshot"] == nil, name + ": no post-takeover screen is retained")
            w.center.shutdown()
        }
        var arbiter = DriveArbiter(idleSeconds: 20, lastHumanInput: Date(timeIntervalSince1970: 0))
        let start = Date(timeIntervalSince1970: 100)
        _ = arbiter.request("codex", at: start)
        arbiter.letThemDrive(at: start)
        check(arbiter.observeSystemIdle(0, at: start.addingTimeInterval(0.75)), "underlying arbiter accepts an idle-only takeover during grace")
        print("MacControlFixReviewTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
