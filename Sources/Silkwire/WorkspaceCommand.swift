import Foundation

enum WorkspaceCommand {
    enum Kind: String { case build, test, search, command }
    enum Label: String {
        case noBuild = "No build run"
        case testsPassed = "Tests passed"
        case noMatches = "No matches"
        case searchCompleted = "Search completed"
        case buildFailed = "Build failed"
    }

    // A search exit is meaningful only for one direct invocation. Quoted patterns
    // and paths are fine; shell expansion, wrappers and compound commands aren't.
    private static let invocation = try! NSRegularExpression(pattern:
        ##"^[ \t]*([-/a-zA-Z0-9_.]+)(?:[ \t]+([-/a-zA-Z0-9_.]+))?(?:[ \t]+(?:[^ \t\r\n;|&<>()$`"'\\#]++|'[^'\r\n]*'|"[^"$`\\\r\n]*")+)*[ \t]*$"##)

    static func kind(_ command: String, named name: String? = nil) -> Kind {
        let range = NSRange(command.startIndex..<command.endIndex, in: command)
        if let match = invocation.firstMatch(in: command, range: range), match.range == range,
           let executable = Range(match.range(at: 1), in: command) {
            let program = String(command[executable])
            let verb = Range(match.range(at: 2), in: command).map { String(command[$0]) }
            switch (program, verb) {
            case ("rg", _), ("/opt/homebrew/bin/rg", _), ("grep", _), ("/usr/bin/grep", _), ("git", "grep"), ("/usr/bin/git", "grep"):
                let nonSearch = ["--files", "--type-list", "--generate", "--help", "--version", "--pcre2-version"]
                if !command.split(whereSeparator: \.isWhitespace).contains(where: { nonSearch.contains(String($0)) }) { return .search }
            default: break
            }
        }
        if name == "build" { return .build }
        if name == "test" { return .test }
        let words = command.split(whereSeparator: \.isWhitespace)
        let program = words.first.map { ($0 as NSString).lastPathComponent }
        let verb = words.dropFirst().first
        switch (program, verb) {
        case ("make", _), ("xcodebuild", _), ("swift", "build"), ("swift", "Scripts/build.swift"): return .build
        case ("swift", "test"), ("swift", "Scripts/test.swift"): return .test
        default: return .command
        }
    }

    static func label(for steps: [[String: Any]]) -> Label? {
        var latest: [String: [String: Any]] = [:]
        for step in steps {
            guard let command = step["command"] as? String else { continue }
            let check = step["check"] as? String ?? step["name"] as? String
            let key = check.map { "check:" + $0 } ?? "command:" + command
            latest[key] = step
        }
        let results = latest.values
        func kind(of step: [String: Any]) -> Kind {
            if let value = step["kind"] as? String, let recorded = Kind(rawValue: value) { return recorded }
            return Self.kind(step["command"] as? String ?? "", named: step["check"] as? String ?? step["name"] as? String)
        }
        let builds = results.filter { kind(of: $0) == .build }
        if builds.contains(where: { $0["status"] as? String == "failed" }) { return .buildFailed }
        guard builds.isEmpty else { return nil }
        if !results.isEmpty, results.allSatisfy({ kind(of: $0) == .test && $0["status"] as? String == "passed" }) {
            return .testsPassed
        }
        let searches = results.filter { kind(of: $0) == .search }
        if !searches.isEmpty, searches.count == results.count,
           searches.allSatisfy({ ["passed", "noMatches"].contains($0["status"] as? String ?? "") }) {
            return searches.allSatisfy { $0["status"] as? String == "noMatches" } ? .noMatches : .searchCompleted
        }
        return .noBuild
    }
}
