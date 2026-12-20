import Foundation
import Darwin

@main struct RepositoryClaimRootReviewTests {
    @MainActor static func main() async throws {
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            print("\(ok ? "PASS" : "FAIL") \(label)")
            if !ok { failures += 1 }
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Silkwire-ClaimRootReview-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let repo = root.appendingPathComponent("source")
        for folder in ["src", "other"] {
            try fm.createDirectory(at: repo.appendingPathComponent(folder), withIntermediateDirectories: true)
            try Data("Synthetic baseline\n".utf8).write(to: repo.appendingPathComponent(folder + "/Shared.swift"))
        }
        let env = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"]
        func git(_ arguments: [String]) async throws {
            let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: arguments, directory: repo, environment: env)
            guard result.exitCode == 0 else { throw nativeFailure("Synthetic Git fixture failed: " + result.stderr) }
        }
        try await git(["init", "-q"])
        try await git(["add", "."])
        try await git(["-c", "user.name=Synthetic", "-c", "user.email=fixture@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "Synthetic fixture"])
        func claim(_ registry: RepositoryClaims, _ source: RepositoryClaimSource, _ path: String, _ owner: String) throws -> WorkspaceTask {
            try registry.begin(owner: owner, folder: UUID().uuidString, title: "Synthetic root-boundary probe", paths: [path], source: source, project: "Synthetic Project", room: owner + " room", roomName: owner + " room", worker: "fg", taskID: nil)
        }
        func collisionRefused(_ registry: RepositoryClaims, _ a: RepositoryClaimSource, _ ap: String, _ b: RepositoryClaimSource, _ bp: String) throws -> Bool {
            _ = try claim(registry, a, ap, "codex")
            do { _ = try claim(registry, b, bp, "claude"); return false }
            catch { return true }
        }
        let controls = RepositoryClaims(root: root.appendingPathComponent("controls"))
        let whole = try await controls.source(repo)
        let nested = try await controls.source(repo.appendingPathComponent("src"))
        check(whole.repository == nested.repository, "nested root resolves to the same Git repository identity")
        check(try collisionRefused(controls, whole, "src/Shared.swift", whole, "src/Shared.swift"), "control: equal root-relative scopes refuse a collision")
        let forward = RepositoryClaims(root: root.appendingPathComponent("forward"))
        check(try collisionRefused(forward, whole, "src/Shared.swift", nested, "Shared.swift"), "root then nested grant refuses the SAME physical file")
        let reverse = RepositoryClaims(root: root.appendingPathComponent("reverse"))
        check(try collisionRefused(reverse, nested, "Shared.swift", whole, "src/Shared.swift"), "nested then root grant refuses the SAME physical file")
        let siblings = RepositoryClaims(root: root.appendingPathComponent("siblings"))
        let other = try await siblings.source(repo.appendingPathComponent("other"))
        _ = try claim(siblings, nested, "Shared.swift", "codex")
        do {
            _ = try claim(siblings, other, "Shared.swift", "claude")
            check(true, "different sibling-root files may be claimed concurrently")
        } catch {
            check(false, "different sibling-root files may be claimed concurrently")
        }
        let clone = root.appendingPathComponent("private-clone")
        try await git(["clone", "-q", repo.path, clone.path])
        let aliases = RepositoryClaims(root: root.appendingPathComponent("aliases"))
        try aliases.alias(clone, source: whole)
        let cloneRoot = try await aliases.source(clone)
        let cloneNested = try await aliases.source(clone.appendingPathComponent("src"))
        check(cloneRoot.repository == whole.repository, "control: registered clone root keeps source identity")
        check(cloneNested.repository == whole.repository, "registered clone descendant keeps source identity")
        print("Independent claim-root review failures: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
