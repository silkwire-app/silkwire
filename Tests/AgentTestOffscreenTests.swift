import AppKit
import Foundation

// The private agent-test copy's offscreen mode (AgentTestOffscreen, agent-test.py --offscreen).
// The window checks are built so nothing can appear even if a rule failed: the test window is
// transparent, ignores the pointer and starts and is moved only far outside every display.
@main struct AgentTestOffscreenTests {
    @MainActor static func main() throws {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        let far = NSRect(x: -30000, y: -30000, width: 420, height: 300)

        // 1. Launcher: an offscreen request to a candidate without support is refused before
        //    anything is copied or launched (an older build would show its window).
        do {
            let fake = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("offscreen-fake-\(UUID().uuidString).app")
            try FileManager.default.createDirectory(at: fake.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: fake) }
            let plist: [String: Any] = ["CFBundleIdentifier": "app.silkwire.staging", "SilkwireEnvironment": "staging", "SilkwireSourceStatus": "clean", "SilkwireAgentTestProtocol": 2]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: fake.appendingPathComponent("Contents/Info.plist"))
            let before = (try? FileManager.default.contentsOfDirectory(atPath: "/private/tmp"))?.filter { $0.hasPrefix("Silkwire-AgentTest-") }.count ?? -1
            let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            job.arguments = ["Scripts/agent-test.py", "launch", "--offscreen", fake.path]
            let err = Pipe(); job.standardError = err; job.standardOutput = Pipe()
            try job.run(); job.waitUntilExit()
            let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let after = (try? FileManager.default.contentsOfDirectory(atPath: "/private/tmp"))?.filter { $0.hasPrefix("Silkwire-AgentTest-") }.count ?? -1
            check(job.terminationStatus != 0 && message.contains("cannot keep its windows off screen") && before == after,
                  "--offscreen refuses a candidate without offscreen support, before making a private copy")
        }
        let launcher = (try? String(contentsOfFile: "Scripts/agent-test.py", encoding: .utf8)) ?? ""
        let build = (try? String(contentsOfFile: "Scripts/build.swift", encoding: .utf8)) ?? ""
        let session = (try? String(contentsOfFile: "Sources/Silkwire/AgentTestSession.swift", encoding: .utf8)) ?? ""
        let app = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        check(launcher.contains("info.update(LSUIElement=True, SilkwireAgentTestOffscreen=True)") && launcher.contains("\"offscreen\": bool(offscreen)"),
              "an offscreen copy has no Dock icon from launch and says so in its session record")
        check(build.contains("info[\"SilkwireAgentTestOffscreenSupport\"] = 1"), "Staging candidates declare offscreen support")
        check(session.contains("guard !AgentTestOffscreen.active else { throw nativeFailure(\"This private copy stays off screen; placeUnderPointer is unavailable\") }"),
              "the controller never brings an offscreen window under the pointer")
        check(app.contains("guard AgentTestOffscreen.install() else") && app.contains("if AgentTestOffscreen.active { FileHandle.standardError.write(Data((refusal.title")
              && app.contains("NSApp.setActivationPolicy(AgentTestOffscreen.active ? .accessory : .regular)"),
              "the app installs the rules before any window, never shows the launch guard's alert offscreen, and stays an accessory")

        // 2. The window rules themselves, in this process.
        check(!AgentTestOffscreen.requested, "a test process never asks for offscreen mode by itself")
        let window = NSWindow(contentRect: far, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.ignoresMouseEvents = true
        let installed = AgentTestOffscreen.install()
        check(installed && AgentTestOffscreen.active, "the rules install")
        guard installed else { print("\(checks - failures) of \(checks) checks passed"); exit(1) }
        check(AgentTestOffscreen.install(), "installing twice is harmless")
        let parked = AgentTestOffscreen.parked
        let displays = NSScreen.screens.map(\.frame)
        func clear(_ frame: NSRect) -> Bool { displays.allSatisfy { !$0.insetBy(dx: -8000, dy: -8000).intersects(frame) } }
        window.orderFront(nil)
        check(window.frame.origin == parked && window.alphaValue == 0 && window.ignoresMouseEvents && clear(window.frame),
              "ordering a window in parks it, transparent and deaf to the pointer, 8000+ points from every display")
        window.makeKeyAndOrderFront(nil); window.orderFrontRegardless()
        check(window.frame.origin == parked, "every way of bringing a window forward leaves it parked")
        window.setFrame(NSRect(x: -20000, y: -20000, width: 900, height: 700), display: false)
        check(window.frame.origin == parked && window.frame.size == NSSize(width: 900, height: 700), "a new frame keeps its size but not its place")
        window.setFrameOrigin(NSPoint(x: -21000, y: -21000)); window.setFrameTopLeftPoint(NSPoint(x: -22000, y: -22000))
        window.setFrame(NSRect(x: -23000, y: -23000, width: 900, height: 700), display: false, animate: true)
        check(window.frame.origin == parked && clear(window.frame), "moving or animating it leaves it parked")
        window.alphaValue = 1
        check(window.alphaValue == 0, "it cannot be made visible")
        check(window.constrainFrameRect(far, to: NSScreen.screens.first).origin == parked, "the system's pull back onto a screen is refused")
        NSApplication.shared.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
        check(!NSRunningApplication.current.isActive && NSApplication.shared.activationPolicy() == .accessory, "the app never becomes active and has no Dock icon")
        window.orderOut(nil); window.close()

        print("\(checks - failures) of \(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}
