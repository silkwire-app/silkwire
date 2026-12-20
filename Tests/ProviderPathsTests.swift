import Foundation
import Darwin

@main struct ProviderPathsTests {
    static func main() throws {
        var checks = 0
        func check(_ value: Bool, _ label: String) { precondition(value, label); checks += 1 }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("Connector paths with spaces-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let home = root.appendingPathComponent("Fake Home")
        let brew = root.appendingPathComponent("Apple Homebrew/bin").path
        let intel = root.appendingPathComponent("Intel Homebrew/bin").path
        let pathBin = root.appendingPathComponent("Custom PATH/bin").path
        let extra = root.appendingPathComponent("Custom npm prefix/bin").path
        let nvm = home.appendingPathComponent(".nvm/versions/node").path
        let fnm = home.appendingPathComponent(".local/share/fnm/node-versions").path
        let children: (String) -> [String] = { path in
            if path == nvm { return [path + "/v9.0.0", path + "/v24.0.0", path + "/v22.0.0"] }
            if path == fnm { return [path + "/v22.0.0", path + "/v24.0.0"] }
            return []
        }
        var locations = ProviderPaths.Locations(home: home, path: "/usr/bin:/bin", systemBins: [brew, intel], extraBins: [extra], childDirectories: children)
        for provider in [ProviderPaths.Provider.claude, .codex] {
            check(ProviderPaths.discover(provider, locations: locations).status == .missing, "empty synthetic home is missing")
            let candidates = ProviderPaths.candidates(provider, locations: locations)
            for bin in [brew, intel, home.appendingPathComponent(".local/bin").path, extra,
                        home.appendingPathComponent(".npm-global/bin").path, home.appendingPathComponent(".npm/bin").path,
                        home.appendingPathComponent(".volta/bin").path, home.appendingPathComponent(".asdf/shims").path,
                        home.appendingPathComponent(".local/share/mise/shims").path, nvm + "/v24.0.0/bin", fnm + "/v24.0.0/installation/bin"] {
                let expected = bin + "/" + provider.rawValue
                check(candidates.contains(expected), "supported launcher location")
                var isolated = locations
                isolated.isExecutable = { $0 == expected }
                let discovery = ProviderPaths.discover(provider, locations: isolated)
                check(discovery.executable == expected && discovery.status == .notChecked, "limited GUI PATH discovers but never authenticates")
            }
            var multiple = locations
            multiple.isExecutable = { candidates.contains($0) }
            check(ProviderPaths.discover(provider, locations: multiple).executable == candidates.first, "documented deterministic precedence")
            check(candidates.first == (provider == .claude ? home.appendingPathComponent(".local/bin/claude").path : brew + "/codex"), "legacy Codex and native Claude preference")
            var custom = locations; custom.path = ":relative:.:" + pathBin + ":" + pathBin + ":/bin"
            let customCandidates = ProviderPaths.candidates(provider, locations: custom)
            check(customCandidates.filter { $0 == pathBin + "/" + provider.rawValue }.count == 1, "absolute PATH supported and deduplicated")
            check(customCandidates.allSatisfy { $0.hasPrefix("/") && !$0.contains("/relative/") }, "empty and relative PATH entries ignored")
            custom.isExecutable = { $0 == pathBin + "/" + provider.rawValue }
            check(ProviderPaths.discover(provider, locations: custom).executable == pathBin + "/" + provider.rawValue, "custom PATH with spaces")
            var managed = locations
            managed.isExecutable = { $0.hasPrefix(nvm + "/") }
            check(ProviderPaths.discover(provider, locations: managed).executable == nvm + "/v24.0.0/bin/" + provider.rawValue, "natural newest-version ordering, not filesystem order")
        }
        // Real filesystem validation uses only synthetic launchers.
        let launcher = home.appendingPathComponent(".local/bin/claude")
        try files.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 0\n".write(to: launcher, atomically: true, encoding: .utf8)
        chmod(launcher.path, 0o600)
        check(!ProviderPaths.isExecutable(launcher.path), "nonexecutable file rejected")
        check(ProviderPaths.discover(.claude, locations: locations).status == .missing, "nonexecutable launcher is missing")
        chmod(launcher.path, 0o700)
        check(ProviderPaths.discover(.claude, locations: locations).executable == launcher.path, "synthetic executable with spaces discovered")
        let directory = root.appendingPathComponent("executable-directory")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        check(!ProviderPaths.isExecutable(directory.path), "searchable directory is not an executable connector")
        let broken = root.appendingPathComponent("broken-link")
        try files.createSymbolicLink(at: broken, withDestinationURL: root.appendingPathComponent("absent"))
        check(!ProviderPaths.isExecutable(broken.path), "broken symlink rejected")
        let link = root.appendingPathComponent("launcher-link")
        try files.createSymbolicLink(at: link, withDestinationURL: launcher)
        check(ProviderPaths.isExecutable(link.path), "working package-manager symlink accepted")
        check(ProviderPaths.firstExecutable([directory.path, broken.path, launcher.path]) == launcher.path, "legacy helper uses same executable validation")
        let applications = home.appendingPathComponent("Applications/Claude.app")
        try files.createDirectory(at: applications, withIntermediateDirectories: true)
        try files.createDirectory(at: home.appendingPathComponent("Applications/ChatGPT.app"), withIntermediateDirectories: true)
        locations.isExecutable = { _ in false }
        check(ProviderPaths.discover(.claude, locations: locations).status == .missing && ProviderPaths.discover(.codex, locations: locations).status == .missing, "desktop app presence proves nothing")
        let npmBin = root.appendingPathComponent("Node install with spaces/bin")
        try files.createDirectory(at: npmBin, withIntermediateDirectories: true)
        let fakeNode = npmBin.appendingPathComponent("node")
        try "#!/bin/sh\nprintf 'synthetic-node-ok'\n".write(to: fakeNode, atomically: true, encoding: .utf8); chmod(fakeNode.path, 0o700)
        let npmCLI = npmBin.appendingPathComponent("codex")
        try "#!/usr/bin/env node\n".write(to: npmCLI, atomically: true, encoding: .utf8); chmod(npmCLI.path, 0o700)
        let launchPath = ProviderPaths.launchPATH(executable: npmCLI.path, locations: locations)
        check(launchPath.components(separatedBy: ":").first == npmBin.path, "resolved launcher's interpreter directory leads child PATH")
        let process = Process(), pipe = Pipe()
        process.executableURL = npmCLI; process.environment = ["PATH": launchPath]; process.standardOutput = pipe
        try process.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        check(process.terminationStatus == 0 && String(decoding: data, as: UTF8.self) == "synthetic-node-ok", "limited-PATH npm shebang executes synthetic interpreter")
        print("PASS: \(checks) injected provider-path checks; synthetic files only")
    }
}
