import Foundation
import AppKit

// A command that matches two ask-first rules (next-build-1, part 3).
//
// Build 7: `evaluate` returned the first rule that matched, the question named only that one, and
// Allow ran the whole command. So "Keychain" approved a deletion nobody mentioned.
// Now: every rule that applies is checked, and one question names them all.
//
// The control center is real; the screen and clock are synthetic. No command runs here: every
// question is answered Deny, except one harmless echo.

@MainActor final class OverlapScreen: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    var targets: [ComputerTarget] = []
    func target(for request: ComputerRequest) -> ComputerTarget { targets.isEmpty ? ComputerTarget() : targets.count == 1 ? targets[0] : targets.removeFirst() }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { ComputerScreenshot(png: Data(), frame: .zero, scale: 1, backend: "synthetic") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { ["performed": request.summary] }
}

@main struct OverlappingRulesTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let base = SilkwireTemporary.directory.appendingPathComponent("overlap-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let screen = OverlapScreen()
        let center = ComputerControlCenter(root: base.appendingPathComponent("Computer Control"), driver: screen, live: false, initialIdle: 3600)
        center.update { $0.rules.append(AskFirstRule(id: "custom-1", title: "Anything about payroll", phrases: ["payroll"])) }
        /// Every question asked for one request, each answered Deny, or Allow when `allow`.
        func questions(_ args: [String: Any], allow: Bool = false) async -> (asked: [ComputerApproval], result: [String: Any]) {
            var asked: [ComputerApproval] = []
            var result: [String: Any]?
            let request = try! ComputerRequest.validate(args)
            let work = Task { @MainActor in result = await center.perform(request, agent: "claude", conversationID: "overlap", projectRoots: [], progress: { _ in }).result }
            let deadline = Date().addingTimeInterval(20)
            while result == nil, Date() < deadline {
                if let next = center.pending.first(where: { question in !asked.contains { $0.id == question.id && $0.ruleTitle == question.ruleTitle } }) {
                    asked.append(next); center.resolve(next.id, allow: allow)
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            _ = await work.value
            return (asked, result ?? [:])
        }
        func names(_ asked: [ComputerApproval], _ titles: [String]) -> Bool { titles.allSatisfy { title in asked.contains { $0.ruleTitle.contains(title) } } }
        let keychain = "Keychain or password-manager access", deleting = "Deleting files outside project folders", server = "Server deploys, service restarts, config changes or databases"
        let stable = "Anything touching the stable Silkwire app or its library", messages = "Sending email or messages"

        var asked = await questions(["action": "shell", "command": "security find-generic-password -s fixture; rm -rf ~/Documents/old-tests"]).asked
        check(asked.count == 1, "one command, one question (asked \(asked.count))")
        check(names(asked, [keychain, deleting]), "a Keychain read that also deletes names both rules (named: \(asked.map(\.ruleTitle)))")
        check(asked.first?.reason.contains("old-tests") == true, "and says what would be deleted (\(asked.first?.reason ?? "no question"))")

        asked = await questions(["action": "shell", "command": "ls ~/Library/Application\\ Support/Silkwire\\ Dev; systemctl restart web; echo hi | mail -s x a@example.invalid"]).asked
        check(asked.count == 1 && names(asked, [stable, messages, server]), "three rules at once are all named in one question (named: \(asked.map(\.ruleTitle)))")

        asked = await questions(["action": "shell", "command": "rm -rf ~/Documents/one; rm -rf ~/Documents/two"]).asked
        check(asked.count == 1 && asked.first?.reason.contains("one") == true && asked.first?.reason.contains("two") == true,
              "two deletions under one rule are both in the question (\(asked.first?.reason ?? "no question"))")

        asked = await questions(["action": "shell", "command": "rm -rf ~/Documents/payroll"]).asked
        check(asked.count == 1 && names(asked, [deleting, "Anything about payroll"]), "a rule the person added is named beside a built-in one (named: \(asked.map(\.ruleTitle)))")

        asked = await questions(["action": "shell", "command": "sqlite3 ~/Projects/x.db 'select 1' && rm -rf ~/Documents/old-tests"]).asked
        check(asked.count == 1 && names(asked, [server, deleting]), "a harmless-looking read doesn't hide the deletion after it (named: \(asked.map(\.ruleTitle)))")

        // A drag starts in one app and ends in another; both ends count.
        screen.targets = [ComputerTarget(appName: "Mail", bundleID: "com.apple.mail", windowTitle: "Inbox"), ComputerTarget(appName: "Passwords", bundleID: "com.apple.Passwords", windowTitle: "Passwords")]
        asked = await questions(["action": "drag", "from": [1, 1], "to": [9, 9]]).asked
        check(asked.count == 1 && names(asked, [messages, keychain]), "a drag from Mail into Passwords names both ends in one question (named: \(asked.map(\.ruleTitle)))")

        // Allow still runs it, once, after that one question.
        screen.targets = []
        let allowed = await questions(["action": "shell", "command": "echo payroll systemctl"], allow: true)
        check(allowed.asked.count == 1 && allowed.result["exitCode"] as? Int == 0 && allowed.result["approvedByJason"] as? Bool == true, "Allow on a single rule runs it as before")

        print(failures == 0 ? "PASS: \(checks) checks" : "FAIL: \(failures) of \(checks) checks")
        exit(failures == 0 ? 0 : 1)
    }
}
