// offwatch OUT.jsonl STOPFILE REPO [--kill]
// Watches the window server for windows owned by private Silkwire agent-test copies that were
// launched --offscreen (their session.json says "offscreen": true). Every few ms it records each
// such window's bounds, alpha, layer and on-screen flag, the frontmost application, and whether
// the private copy is active. A VIOLATION is: a window overlapping any active display with
// alpha > 0, or the private copy becoming active/frontmost. With --kill the copy is killed at once.
// Copies not launched --offscreen are only noted, never touched. Runs until STOPFILE exists.
import AppKit
import CoreGraphics
import Darwin

let args = CommandLine.arguments
guard args.count >= 4 else { print("usage: offwatch OUT STOP REPO [--kill]"); exit(2) }
let out = URL(fileURLWithPath: args[1]), stop = args[2], kill = args.contains("--kill")
let repo = URL(fileURLWithPath: args[3]).resolvingSymlinksInPath().path
guard FileManager.default.fileExists(atPath: repo + "/.git") else { fatalError("Choose the isolated Git checkout") }
FileManager.default.createFile(atPath: out.path, contents: nil)
let handle = try! FileHandle(forWritingTo: out)
func log(_ object: [String: Any]) {
    var o = object; o["t"] = Date().timeIntervalSince1970
    handle.write(try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])); handle.write("\n".data(using: .utf8)!)
}
func exePath(_ pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : nil
}
func displays() -> [CGRect] {
    var count: UInt32 = 0; CGGetActiveDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count)); CGGetActiveDisplayList(count, &ids, &count)
    return ids.map { CGDisplayBounds($0) }
}
var classified: [pid_t: Bool] = [:] // pid -> monitored (offscreen copy)
var seen: [Int: String] = [:]       // window number -> last description
var frontmost = ""
var samples = 0, violations = 0, monitoredWindows = Set<Int>(), monitoredPids = Set<pid_t>()
log(["event": "start", "displays": displays().map { [$0.minX, $0.minY, $0.width, $0.height] }, "kill": kill])
while !FileManager.default.fileExists(atPath: stop) {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.003))
    samples += 1
    let screens = displays()
    let front = NSWorkspace.shared.frontmostApplication
    let frontName = "\(front?.localizedName ?? "?") pid \(front?.processIdentifier ?? 0)"
    if frontName != frontmost { frontmost = frontName; log(["event": "frontmost", "app": frontName]) }
    guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { continue }
    for w in list {
        guard let pid = w[kCGWindowOwnerPID as String] as? pid_t else { continue }
        if classified[pid] == nil {
            var monitored = exePath(pid)?.hasPrefix(repo + "/output/tests/") == true
            if let path = exePath(pid), path.hasPrefix("/private/tmp/Silkwire-AgentTest-") {
                let root = String(path.split(separator: "/", omittingEmptySubsequences: true).prefix(3).joined(separator: "/"))
                let marker = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "/" + root + "/session.json")))) as? [String: Any]
                monitored = marker?["offscreen"] as? Bool == true && (marker?["candidate"] as? String)?.hasPrefix(repo + "/") == true
                log(["event": "private-copy", "pid": pid, "root": "/" + root, "offscreen": monitored])
            }
            classified[pid] = monitored
        }
        guard classified[pid] == true else { continue }
        monitoredPids.insert(pid)
        let number = w[kCGWindowNumber as String] as? Int ?? -1
        monitoredWindows.insert(number)
        let b = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
        let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        let alpha = w[kCGWindowAlpha as String] as? Double ?? -1
        let onscreen = w[kCGWindowIsOnscreen as String] as? Bool ?? false
        let layer = w[kCGWindowLayer as String] as? Int ?? 0
        let overlaps = screens.contains { $0.intersects(rect) && rect.width > 0 && rect.height > 0 }
        let desc = String(format: "%.0f,%.0f %.0fx%.0f a=%.2f on=%d layer=%d overlaps=%d", rect.minX, rect.minY, rect.width, rect.height, alpha, onscreen ? 1 : 0, layer, overlaps ? 1 : 0)
        if seen[number] != desc { seen[number] = desc; log(["event": "window", "pid": pid, "window": number, "state": desc]) }
        if overlaps && alpha > 0 && onscreen {
            violations += 1; log(["event": "VIOLATION", "why": "window on a display and not transparent", "pid": pid, "window": number, "state": desc])
            if kill { Darwin.kill(pid, SIGKILL); log(["event": "killed", "pid": pid]) }
        }
    }
    for pid in monitoredPids {
        guard let app = NSRunningApplication(processIdentifier: pid) else { continue }
        if app.isActive || front?.processIdentifier == pid {
            violations += 1; log(["event": "VIOLATION", "why": "private copy became active", "pid": pid])
            if kill { Darwin.kill(pid, SIGKILL); log(["event": "killed", "pid": pid]) }
        }
    }
}
log(["event": "stop", "samples": samples, "violations": violations, "monitoredWindows": monitoredWindows.count, "monitoredPids": Array(monitoredPids)])
print("samples \(samples) violations \(violations) windows \(monitoredWindows.count) pids \(monitoredPids.sorted())")
