import Foundation
import AppKit

@MainActor private final class R2Driver: ComputerDriving {
    var backendName = "synthetic-review"
    var lastSyntheticEvent = Date.distantPast
    var clock: () -> Date = Date.init
    var afterEvents: (() -> Void)?
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Synthetic") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot {
        ComputerScreenshot(png: Data([0x89,0x50,0x4e,0x47]), frame: CGRect(x: 0, y: 0, width: 4, height: 4), scale: 1, backend: backendName)
    }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        guard shouldContinue() else { return ["interrupted": true] }
        lastSyntheticEvent = clock(); afterEvents?()
        return ["performed": "synthetic step"]
    }
}
@MainActor private final class R2World {
    var now = Date(), hardware = Date.distantPast
    let driver = R2Driver()
    var center: ComputerControlCenter!
}
@main struct MacControlRound2ReviewTests {
    @MainActor static func main() async throws {
        var checks = 0, failures = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1; if !condition { failures += 1 }
            print((condition ? "PASS: " : "FAIL: ") + label)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacRound2-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try ComputerRequest.parse("<<COMPUTER {\"action\":\"click\",\"x\":10,\"y\":10}>>")!
        for name in ["early-monitored-key", "accumulated-deliberate-motion", "repeated-sub-jitter"] {
            let w = R2World()
            w.center = ComputerControlCenter(root: root.appendingPathComponent(name), driver: w.driver, live: false, initialIdle: 3600,
                systemIdle: { [unowned w] in max(0, w.now.timeIntervalSince(max(w.hardware, w.driver.lastSyntheticEvent))) })
            w.center.clock = { [unowned w] in w.now }; w.driver.clock = { [unowned w] in w.now }
            w.center.letThemDrive()
            w.driver.afterEvents = { [unowned w] in
                w.now = w.now.addingTimeInterval(name == "early-monitored-key" ? 0.1 : 0.75)
                if name == "early-monitored-key" { w.hardware = w.now; w.center.humanInput() }
                else {
                    let count = name == "repeated-sub-jitter" ? 30 : 3
                    let delta = name == "repeated-sub-jitter" ? 1.0 : 8.0
                    for _ in 0..<count {
                        w.now = w.now.addingTimeInterval(0.01); w.hardware = w.now
                        w.center.humanInput(pointerDelta: delta)
                    }
                }
            }
            let result = await w.center.perform(request, agent: "codex", conversationID: "review", projectRoots: [], progress: { _ in }).result
            let jitter = name == "repeated-sub-jitter"
            check(jitter ? result["interrupted"] == nil : result["interrupted"] as? Bool == true, name + (jitter ? ": individually sub-jitter events remain harmless" : ": genuine monitored input interrupts"))
            check(jitter ? result["screenshot"] != nil : result["screenshot"] == nil, name + ": capture retention matches takeover decision")
            w.center.shutdown()
        }
        print("MacControlRound2ReviewTests: \(checks) checks, \(failures) failures")
        if failures != 0 { exit(1) }
    }
}
