import Foundation
import AppKit

// Approving a step is not taking the wheel, and the driver's own events are never Jason.
//
// Tonight in Staging: Jason pressed "Allow once", that press was read as "you took the
// wheel", the driver paused, and he had to press "Let them drive" too. The cause was the
// OS idle-count fallback overruling what the event monitors and the invitation had already
// settled: the button acts on mouse-up (which the monitors don't watch), and the hand
// leaving the mouse during the invitation grace (which the monitors dismiss) still reset
// the OS count, so the fallback withdrew the invitation the press had just made.
//
// Everything here is synthetic: a fake clock, a fake OS idle count and a fake driver.
// No real pointer, keyboard or screen is touched.
@MainActor final class WheelSyntheticDriver: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    var target = ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Untitled")
    var performed: [String] = []
    var clock: () -> Date = Date.init
    /// Events are posted `steps` times; `beforeStep` lets (fake) time pass between them.
    var steps = 1
    var beforeStep: ((Int) -> Void)?
    /// Events actually posted, so a test can see that nothing followed a takeover.
    var posted = 0
    /// Runs after the action's events were posted, while the action is still in flight.
    var afterEvents: (() -> Void)?
    /// Runs inside the follow-up screenshot (capture time).
    var onScreenshot: (() -> Void)?
    func target(for request: ComputerRequest) -> ComputerTarget { target }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot {
        onScreenshot?()
        return ComputerScreenshot(png: Data([0x89, 0x50, 0x4e, 0x47]), frame: CGRect(x: 0, y: 0, width: 4, height: 4), scale: 1, backend: "synthetic")
    }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        for step in 0..<steps {
            beforeStep?(step)
            guard shouldContinue() else { return ["interrupted": true, "performed": "completed \(step) of \(steps) steps"] }
            lastSyntheticEvent = clock()  // what NativeComputerDriver.post records
            posted += 1
            try await Task.sleep(for: .milliseconds(5))
        }
        afterEvents?()
        performed.append(request.summary)
        return ["performed": request.summary]
    }
}

@main struct ComputerApprovalWheelTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func wait(_ seconds: Double, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                if Date() > deadline { return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return true
        }
        let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("output/tests/ComputerApprovalWheel-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        func request(_ json: String) -> ComputerRequest { try! ComputerRequest.parse("<<COMPUTER " + json + ">>")! }

        /// One world: a fake clock, Jason's last hardware input, and a center whose OS idle
        /// count reports the latest of Jason's input and the driver's own posted events
        /// (the worst case: synthetic events reset the OS count too).
        @MainActor final class World {
            var now = Date()
            var lastHardware = Date().addingTimeInterval(-3600)
            let driver = WheelSyntheticDriver()
            var center: ComputerControlCenter!
        }
        func world(_ name: String) -> World {
            let w = World()
            w.center = ComputerControlCenter(root: base.appendingPathComponent(name), driver: w.driver, live: false, initialIdle: 3600,
                                             systemIdle: { [unowned w] in max(0, w.now.timeIntervalSince(max(w.lastHardware, w.driver.lastSyntheticEvent))) })
            w.center.clock = { [unowned w] in w.now }
            w.driver.clock = { [unowned w] in w.now }
            return w
        }
        /// Jason's real input `after` seconds: the monitors see it unless `monitored` is false
        /// (a mouse-up, or a key before Accessibility is granted). nil pointer = a press.
        func jason(_ w: World, after seconds: Double, pointer: Double? = nil, monitored: Bool = true) {
            w.now = w.now.addingTimeInterval(seconds); w.lastHardware = w.now
            if monitored { w.center.humanInput(pointerDelta: pointer) }
        }
        func start(_ w: World, _ json: String) -> Task<ComputerOutcome, Never> {
            let r = request(json)
            return Task { @MainActor in await w.center.perform(r, agent: "claude", conversationID: "wheel-room", projectRoots: [], progress: { _ in }) }
        }
        let takeover = "You took the wheel"
        let messages = ComputerTarget(appName: "Messages", bundleID: "com.apple.MobileSMS", windowTitle: "Messages", bundlePath: "/System/Applications/Messages.app")

        // 1. A slow press on "Allow once": the approved click runs, with no Let them drive.
        do {
            let w = world("slow-allow"); w.driver.target = messages
            let task = start(w, #"{"action":"click","x":40,"y":40}"#)
            let asked = await wait(5) { !w.center.pending.isEmpty }
            check(asked, "a click into Messages asks first")
            jason(w, after: 1, pointer: 40)          // reaching for the button
            check(w.center.notice?.contains(takeover) != true, "reaching for the question's buttons does not say “You took the wheel”")
            jason(w, after: 0.3)                     // mouse-down on Allow once
            jason(w, after: 0.4, monitored: false)   // mouse-up 0.4 s later: the button acts here
            if let id = w.center.pending.first?.id { w.center.resolve(id, allow: true) }
            check(w.center.notice?.contains(takeover) != true, "after Allow there is no “You took the wheel” notice")
            let ran = await wait(4) { !w.driver.performed.isEmpty }
            check(ran, "one Allow lets the approved click run without pressing Let them drive")
            if !ran { task.cancel() }
            let result = await task.value.result
            check(result["approvedByJason"] as? Bool == true && result["interrupted"] == nil, "the approved click is reported done, not interrupted")
            check(w.center.notice?.contains(takeover) != true, "the press on Allow is not a takeover")
        }

        // 2. The hand leaving the mouse right after Allow, while the click finishes and the
        //    follow-up screenshot is taken: not a takeover (no performed + interrupted).
        do {
            let w = world("hand-off-after-allow"); w.driver.target = messages
            w.driver.afterEvents = { [unowned w] in jason(w, after: 0.7, pointer: 12) }
            let task = start(w, #"{"action":"click","x":40,"y":40}"#)
            _ = await wait(5) { !w.center.pending.isEmpty }
            jason(w, after: 1, pointer: 40)
            jason(w, after: 0.3)
            jason(w, after: 0.1, monitored: false)
            if let id = w.center.pending.first?.id { w.center.resolve(id, allow: true) }
            let ran = await wait(4) { !w.driver.performed.isEmpty }
            if !ran { task.cancel() }
            let result = await task.value.result
            check(ran && result["interrupted"] == nil, "moving the hand off the mouse just after Allow does not mark the click interrupted")
            check(result["screenshot"] != nil, "the follow-up screenshot is kept")
            check(w.center.notice?.contains(takeover) != true, "the driver is not paused after the approved click")
        }

        // 3. A slow press on "Let them drive" is the same bug in the banner: the invitation holds.
        do {
            let w = world("slow-let-them-drive")
            jason(w, after: 0, pointer: 30)          // Jason was just working, so Claude must wait
            let task = start(w, #"{"action":"click","x":40,"y":40}"#)
            _ = await wait(5) { if case .waiting = w.center.wheel { return true }; return false }
            jason(w, after: 0.5)                     // mouse-down on Let them drive
            jason(w, after: 0.4, monitored: false)   // mouse-up: the button acts here
            w.center.letThemDrive()
            let ran = await wait(4) { !w.driver.performed.isEmpty }
            check(ran, "a slow press on Let them drive does not withdraw its own invitation")
            if !ran { task.cancel() }
            _ = await task.value
        }

        // 4. The driver's own events never count as Jason, even when the OS idle count sees them.
        do {
            let w = world("synthetic-only")
            // A long action: each posted event lands 0.3 s after the last (1.8 s in all),
            // then a slow 1.2 s capture.
            w.driver.steps = 6
            w.driver.beforeStep = { [unowned w] _ in w.now = w.now.addingTimeInterval(0.3) }
            w.driver.onScreenshot = { [unowned w] in w.now = w.now.addingTimeInterval(1.2) }
            let result = await start(w, #"{"action":"drag","from":[10,10],"to":[300,300]}"#).value.result
            check(result["ok"] as? Bool == true && result["interrupted"] == nil, "the driver's own posted events never mark its action interrupted")
            check(!(result["performed"] != nil && result["interrupted"] != nil), "no result is both performed and interrupted from synthetic input")
            check(result["screenshot"] != nil && w.center.notice?.contains(takeover) != true, "its follow-up screenshot is kept and nobody took the wheel")
        }

        // 5. Jitter the monitors already dismissed is not brought back by the OS idle count.
        do {
            let w = world("jitter")
            w.driver.afterEvents = { [unowned w] in jason(w, after: 3, pointer: 0.5) }
            let result = await start(w, #"{"action":"click","x":40,"y":40}"#).value.result
            check(result["interrupted"] == nil && w.center.notice?.contains(takeover) != true, "sub-jitter motion dismissed by the monitors is not a takeover")
        }

        // 6. Real takeovers still work after an approval: input after the grace, seen by the
        //    monitors, and input only the OS idle count saw (a key before Accessibility).
        for (name, monitored) in [("real-key", true), ("real-unmonitored", false)] {
            let w = world(name); w.driver.target = messages
            w.driver.afterEvents = { [unowned w] in jason(w, after: 2, monitored: monitored) }
            let task = start(w, #"{"action":"click","x":40,"y":40}"#)
            _ = await wait(5) { !w.center.pending.isEmpty }
            jason(w, after: 1, pointer: 40); jason(w, after: 0.3); jason(w, after: 0.1, monitored: false)
            if let id = w.center.pending.first?.id { w.center.resolve(id, allow: true) }
            let ran = await wait(4) { !w.driver.performed.isEmpty }
            if !ran { task.cancel() }
            let result = await task.value.result
            check(ran && result["interrupted"] as? Bool == true && result["screenshot"] == nil, "Jason's real input 2 s after Allow still takes the wheel (" + (monitored ? "monitors" : "OS idle count only") + ")")
            check(w.center.notice?.contains(takeover) == true, "and the driver pauses for him (" + name + ")")
        }

        // 8. Long approved actions (six steps, 0.8 s apart). Jason's input 0.75 s after the first
        //    step is inside the invitation grace but beyond the 0.5 s synthetic-event window.
        //    A real takeover (a key the monitors missed, a key they saw, deliberate motion)
        //    stops the action at once: no further events, no screenshot. A small hand-off
        //    does not. Jitter (moves under 2 pt) never adds up to a takeover, however many,
        //    but neither does it hide real moves made among it.
        enum Input { case missedKey, seenKey, deliberateMotion, handOff, repeatedJitter, jitterAndDeliberate, justUnder, atLine }
        for (name, input, viaAllow) in [("missed key", Input.missedKey, true), ("seen key", .seenKey, true), ("deliberate motion", .deliberateMotion, true),
                                        ("hand-off", .handOff, true), ("missed key after Let them drive", .missedKey, false),
                                        ("repeated jitter", .repeatedJitter, true), ("repeated jitter after Let them drive", .repeatedJitter, false),
                                        ("deliberate motion among jitter", .jitterAndDeliberate, true), ("22 pt of real moves", .justUnder, true),
                                        ("24 pt of real moves, 2 pt ones included", .atLine, true)] {
            let w = world("long-" + name.replacingOccurrences(of: " ", with: "-"))
            if viaAllow { w.driver.target = messages } else { jason(w, after: 0, pointer: 30) }
            w.driver.steps = 6
            w.driver.beforeStep = { [unowned w] step in
                guard step > 0 else { return }
                guard step == 1 else { w.now = w.now.addingTimeInterval(0.8); return }
                w.now = w.now.addingTimeInterval(0.75); w.lastHardware = w.now
                switch input {
                case .missedKey: break
                case .seenKey: w.center.humanInput()
                case .deliberateMotion: for _ in 0..<4 { w.center.humanInput(pointerDelta: 10) }
                case .handOff: w.center.humanInput(pointerDelta: 5); w.center.humanInput(pointerDelta: 3)
                case .repeatedJitter: for _ in 0..<40 { w.center.humanInput(pointerDelta: 1.9) }   // 76 pt of jitter
                case .jitterAndDeliberate:
                    for i in 0..<43 { w.center.humanInput(pointerDelta: i % 14 == 13 ? 8 : 1) }    // 40 × 1 pt + 3 × 8 pt
                case .justUnder: w.center.humanInput(pointerDelta: 2); for _ in 0..<2 { w.center.humanInput(pointerDelta: 10) } // 22 pt
                case .atLine: for d in [2.0, 2, 10, 10] { w.center.humanInput(pointerDelta: d) }        // 24 pt: a 2 pt move is real
                }
                w.now = w.now.addingTimeInterval(0.05)
            }
            let task = start(w, #"{"action":"drag","from":[10,10],"to":[300,300]}"#)
            if viaAllow {
                _ = await wait(5) { !w.center.pending.isEmpty }
                jason(w, after: 1, pointer: 40); jason(w, after: 0.3); jason(w, after: 0.4, monitored: false)
                if let id = w.center.pending.first?.id { w.center.resolve(id, allow: true) }
            } else {
                _ = await wait(5) { if case .waiting = w.center.wheel { return true }; return false }
                jason(w, after: 0.5); jason(w, after: 0.4, monitored: false)
                w.center.letThemDrive()
            }
            let finished = await wait(8) { w.driver.posted > 0 && w.center.current.isEmpty }
            if !finished { task.cancel() }
            let result = await task.value.result
            if input == .handOff {
                check(w.driver.posted == 6 && result["interrupted"] == nil && result["screenshot"] != nil, "long action: a small hand-off 0.75 s after Allow lets all six steps run")
            } else if input == .repeatedJitter || input == .justUnder {
                check(w.driver.posted == 6 && result["interrupted"] == nil && result["screenshot"] != nil, "long action: \(name) at 0.75 s lets all six steps run (posted \(w.driver.posted))")
                check(w.center.notice?.contains(takeover) != true, "long action: \(name) is not a takeover")
            } else {
                check(w.driver.posted == 1, "long action: \(name) at 0.75 s posts no further events (posted \(w.driver.posted))")
                check(result["interrupted"] as? Bool == true && result["screenshot"] == nil, "long action: \(name) at 0.75 s interrupts with no screenshot kept")
                check(w.center.notice?.contains(takeover) == true, "long action: \(name) shows the takeover")
            }
        }

        // 7. Deny is unchanged: nothing runs and Jason is not invited.
        do {
            let w = world("deny"); w.driver.target = messages
            let task = start(w, #"{"action":"click","x":40,"y":40}"#)
            _ = await wait(5) { !w.center.pending.isEmpty }
            jason(w, after: 1, pointer: 40); jason(w, after: 0.3)
            if let id = w.center.pending.first?.id { w.center.resolve(id, allow: false) }
            let result = await task.value.result
            check(result["denied"] as? Bool == true && w.driver.performed.isEmpty && !w.center.desk.arbiter.invited, "Deny runs nothing and invites nobody")
        }

        print("ComputerApprovalWheelTests: \(checks) checks, \(failures) failures; synthetic clock, idle count and driver only")
        exit(failures == 0 ? 0 : 1)
    }
}
