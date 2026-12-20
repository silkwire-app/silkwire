import Foundation
import Darwin

@MainActor final class EveReviewConnector: SetupSignInConnector {
    var end: ((SetupSignInEnd) -> Void)?
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) { end = ended; return (true, "") }
    func cancel() {}
}
@main struct EveOnboardingReviewTests {
    @MainActor static func main() throws {
        var failed = 0
        func check(_ ok: Bool, _ name: String) { print("\(ok ? "PASS" : "FAIL") \(name)"); if !ok { failed += 1 } }
        let instant = Date(timeIntervalSince1970: 1000)
        let connector = EveReviewConnector()
        let accounts = SetupAccounts(connector: connector, installed: { _ in true }, refresh: { true }, now: { instant })
        accounts.checkAgain(loading: false)
        accounts.signIn("codex", details: [], loading: false)
        connector.end?(.confirmed)
        let old = ConnectionDetail(agent: "codex", installed: true, signedIn: false, account: "fixture", model: "fixture", effort: "fixture", speed: "fixture", permissions: "fixture", usage: [], models: [], note: nil, checkedAt: instant)
        check(accounts.status("codex", details: [old], loading: true) == .signedIn, "equal timestamp stale reading cannot undo confirmed sign-in while refresh is pending")
        let source = try String(contentsOfFile: "Sources/Silkwire/Onboarding.swift", encoding: .utf8)
        let start = source.range(of: "private func go(_ next: SetupStep)")!
        let end = source.range(of: "private func primary()", range: start.upperBound..<source.endIndex)!
        let go = String(source[start.lowerBound..<end.lowerBound])
        check(go.contains("guard setup.update") || go.contains("if setup.update"), "step navigation checks durable progress save before advancing")
        check(!SetupAccountCopy.requirement("codex").contains("sign-in won't be confirmed"), "account authentication is not advertised as proof of plan entitlement")
        check(!SetupAccountCopy.line(.cancelled, provider: "codex").contains("Nothing was changed"), "cancelling browser flow does not promise provider account was unchanged")
        print("Eve review: \(failed) failures")
        if failed > 0 { exit(1) }
    }
}
