import Foundation
import Combine

enum BlockCause: String, Codable, CaseIterable {
    case mac = "macOS access", rule = "Silkwire rule", sandbox = "Provider sandbox"
    case format = "Request format", route = "Another route", unknown = "Cause unknown"
}

enum BlockLane: String, Codable {
    case project = "Project files", workspace = "Workspace", web = "Web", computer = "Computer Control"
    case provider = "Provider", background = "Background job", check = "Pre-build check", guest = "Guest tools"
    var example: String {
        switch self {
        case .workspace: return #"<<WORK_PROJECT {"action":"begin","folderId":"ID"}>>"#
        case .web: return #"<<INSPECT_WEB {"url":"https://approved.example"}>>"#
        case .computer: return #"<<COMPUTER {"action":"screenshot"}>>"#
        default: return #"<<READ_PROJECT {"action":"read","folderId":"ID","path":"file.md"}>>"#
        }
    }
}

/// Only host-authored descriptions cross the history boundary. The full tool result,
/// command, error, prompt and provider metadata must never be encoded here.
struct BlockReason: LocalizedError {
    let cause: BlockCause
    let sentence: String
    var errorDescription: String? { sentence }
    init(_ cause: BlockCause, _ sentence: String) { self.cause = cause; self.sentence = sentence }

    static let mac = Self(.mac, "macOS denied access. Check file permissions and Privacy & Security settings.")
    static let ask = Self(.rule, "Silkwire requires approval for this ask-first item. Ask Jason before continuing.")
    static let limit = Self(.rule, "Silkwire reached the limit for this reply. Continue in a new reply.")
    static let paused = Self(.rule, "Silkwire paused at the workspace step limit. Choose Continue to stay in this workspace.")
    static let disconnected = Self(.rule, "Silkwire has this connection switched off. Check the connection in Permissions.")
    static let webBlocked = Self(.rule, "Silkwire blocked a web action under its browsing rules. Check the inspection result and use an approved read-only action.")
    static let command = Self(.unknown, "The command reported a failure. Check the error output in the receipt.")
    static let revision = Self(.rule, "Silkwire could not verify the starting revision as a usable commit. Choose an existing revision and check again.")
    static func off(_ lane: BlockLane) -> Self {
        Self(.rule, "Silkwire has \(lane.rawValue) access switched off. Check Project settings and Permissions.")
    }
    static func outside(copy: String?, computer: Bool) -> Self {
        var text = "Silkwire refused this path because it is outside the shared folders. "
        if let copy { text += "A possible copy is at \(copy). Verify its checksum or revision before relying on it." }
        else { text += "Jason can share this folder in Project settings." }
        if computer { text += " Computer Control is on and can request access under its own rules." }
        return Self(copy != nil || computer ? .route : .rule, text)
    }
    static func denied(_ error: Error) -> Bool {
        let e = error as NSError
        return (e.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES), Int(EROFS)].contains(e.code))
            || (e.domain == NSCocoaErrorDomain && [NSFileReadNoPermissionError, NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError].contains(e.code))
    }
    static func format(_ lane: BlockLane, _ detail: String = "The request needs valid JSON with an action.") -> Self {
        Self(.format, detail + " Send one request like " + lane.example)
    }
    // Older brokers still return string errors. Recognize only their fixed diagnostics.
    static func local(_ message: String, lane: BlockLane) -> Self {
        let text = message.lowercased()
        func has(_ fragments: String...) -> Bool { fragments.contains { text.contains($0) } }
        if message == mac.sentence { return mac }
        if message == revision.sentence { return revision }
        if has("the most silkwire allows", "project reads", "twice in this reply") {
            return Self(.rule, "Silkwire reached a Project read limit. Use the results already supplied or resume in a new reply.")
        }
        if has("file-data budget", "byte limit", "file grew beyond", "over 16 mb") {
            return Self(.rule, "Silkwire reached the file size or data budget. Request a smaller file or range.")
        }
        if has("inspection limit", "already used its 4") {
            return Self(.rule, "Silkwire allows four web inspections per reply. Continue in a new reply.")
        }
        if has("supply utf-8 content") {
            return Self(.format, #"A write needs content and the last hash, or null for a new file. Send <<WORK_PROJECT {"action":"write","path":"new.txt","content":"text","expectedSha256":null}>>"#)
        }
        if has("supply find text") {
            return Self(.format, #"A replace needs find and replace text. Send <<WORK_PROJECT {"action":"replace","path":"file.txt","find":"old","replace":"new"}>>"#)
        }
        if has("supply either one command", "each check needs", "check names must") {
            return Self(.format, #"Use one command or up to eight uniquely named checks. Send <<WORK_PROJECT {"action":"run","command":"swift test"}>>"#)
        }
        if has("relative path is required") {
            return Self(.format, #"The request is missing a relative path. Send <<WORK_PROJECT {"action":"read","path":"file.txt"}>>"#)
        }
        if has("only approved sites", "unapproved site", "not an approved") { return webBlocked }
        if has("only these sites can be inspected") {
            return Self(.rule, "Silkwire stopped a teammate from opening a site that isn’t on the allowed list. Add the site in Permissions to allow it.")
        }
        if has("uncommitted changes") { return Self(.rule, "Silkwire needs a clean checkout. Commit the changes and check again.") }
        if has("without credentials") { return Self(.rule, "Silkwire requires a bounded request without credentials. Remove secrets and shorten the request.") }
        if has("browser-test package", "a usable browser executable", "a declared javascript dependency", "a python test dependency") {
            return Self(.unknown, "A test dependency could not be verified. Run the pre-build check to identify the missing tool.")
        }
        if has("ask-first", "the user said no", "needs approval") { return ask }
        if has("limit reached", "budget", "reached the limit", "already used", "steps used", "reads in this reply", "the most silkwire allows", "twice in this reply", "per-reply", "this reply reached") { return limit }
        if has(" is off", "switched off", "not enabled", "never offered", "not granted", "not been granted", "no folders are granted") { return off(lane) }
        if has("stand alone", "second request") && !has("valid json") { return format(lane, "The request must stand alone.") }
        if has("remove duplicate keys") { return format(lane, "Remove duplicate keys or a trailing comma from the JSON.") }
        if has("that workspace action is not offered") { return format(lane, "That workspace action is not offered.") }
        if has("json needs a text action") { return format(lane, "The JSON needs a text action field.") }
        if has("malformed", "valid json", "invalid json", "request is invalid", "missing workspace action") { return format(lane) }
        if has("isn’t an argument", "isn't an argument", "isn't offered", "send only", "relative path", "one command or", "use a positive", "needs a name", "supply local commands", "only scoped", "use a folderid") {
            return format(lane, "The action or its fields do not match this tool.")
        }
        if has("unavailable or is a link", "does not exist", "no such file") {
            return Self(.unknown, "The file could not be opened. Check the path and use a regular file instead of a link.")
        }
        if has("excluded", "protected", "not allowed", "only approved") {
            return Self(.rule, "Silkwire excludes this target. Choose a permitted target in the current Project.")
        }
        if has("hash", "sha256", "already completed", "changed after", "stale") {
            return Self(.rule, "Silkwire stopped a repeated or stale edit. Read the file and verify its current hash.")
        }
        if has("workspace first", "existing workspace", "original workspace", "still using", "paused", "already active") {
            return Self(.rule, "Silkwire cannot switch or overlap workspaces. Check the active workspace and its running jobs.")
        }
        return Self(.unknown, "\(lane.rawValue) reported a failure without a verified cause. Check the last step before retrying.")
    }
    static func provider(_ failure: ProviderTurnFailure?, provider: String, last: String, event: String) -> Self {
        let name = ["Codex","Claude","OpenClaw","Grok","OpenRouter","Anthropic","OpenAI","xAI","SpaceXSI"].first { $0.lowercased() == provider.lowercased() } ?? "The provider"
        if failure?.category == "sandbox" {
            return Self(.sandbox, "\(name) reported a sandbox denial. Use a permitted tool or ask Jason to review the provider settings.")
        }
        if let failure, failure.kind != .unknown {
            // ProviderTurnFailure.parse returns a fixed vocabulary, never the supplied description.
            let known = ProviderTurnFailure.parse(["code":failure.category], provider:name)
            if known.kind != .unknown {
                return Self(.unknown, "\(name) reported \(known.reason) after \(last). Check the provider’s reply before retrying.")
            }
        }
        return Self(.unknown, "\(name) reported \(event) after \(last). Check the reply and connection before retrying.")
    }
}

@MainActor final class BlockList: ObservableObject {
    struct Entry: Codable, Identifiable {
        let id: UUID
        let date: Date
        let agent: String
        let lane: BlockLane
        let action: String
        let target: String
        let cause: BlockCause
        let reason: String
    }
    struct Fix: Codable { let build: String; let count: Int }
    struct History: Codable {
        var entries: [Entry] = []
        var fixes: [String: Fix] = [:]
    }
    @Published private(set) var history = History()
    @Published private(set) var problem: String?
    private let file: URL
    init(directory: URL) {
        file = directory.appendingPathComponent("Block list.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileReadUnknown) }
            history = try JSONDecoder().decode(History.self, from: Data(contentsOf: file))
        } catch { problem = "Could not read the block list. Check the library before clearing it." }
    }
    private func save() {
        do {
            try JSONEncoder().encode(history).write(to: file, options: .atomic)
            problem = nil
        } catch { problem = "Could not save the block list. Check library access and free space." }
    }
    private static let actions = Set("read list tree search stat write replace apply checkpoint run preview begin finish release review integrate board handoff diagnostic inspect shell screenshot click type key open task wait reply connect send request build test source revision workspace tools browser transfer check artifact diff artifacts manual briefing".split(separator: " ").map(String.init))
    static func action(_ value: String) -> String { actions.contains(value) ? value : "request" }
    static func target(path: String?, command: String?) -> String {
        if let command {
            let word = command.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            let program = (word as NSString).lastPathComponent
            guard word.hasPrefix("/") || word.hasPrefix("./") || word == program,
                  program.range(of: #"^[A-Za-z][A-Za-z0-9_.+-]{0,31}$"#, options: .regularExpression) != nil,
                  HostLane.redact(program) == program, !NativeScopedRoot.excluded(program) else { return "command" }
            return program
        }
        guard let path, !path.isEmpty, path.contains("/") || !path.contains(" "), path.utf8.count <= 512, HostLane.redact(path) == path,
              path.range(of: #"^[\p{L}\p{N}_./~ -]+$"#, options: .regularExpression) != nil,
              path.range(of: #"(?:[a-zA-Z0-9_-]{32,}|\s-|\.\.)"#, options: .regularExpression) == nil,
              !path.split(separator: "/").contains(where: { NativeScopedRoot.excluded(String($0)) }) else { return "—" }
        return path
    }
    func record(_ reason: BlockReason, agent: String, lane: BlockLane, action: String,
                path: String? = nil, command: String? = nil) {
        let who = agents.contains(agent) || OpenRouterSeat.owns(agent) || ["Jason","Builder"].contains(agent) ? agent : "Guest"
        var sentence = reason.sentence
        if let start = sentence.range(of: "A possible copy is at "), let end = sentence.range(of: ". Verify its checksum", range: start.upperBound..<sentence.endIndex) {
            let range = start.upperBound..<end.lowerBound
            let path = Self.target(path: String(sentence[range]), command: nil)
            if path == "—" { sentence.replaceSubrange(range, with: "a shared location (path withheld)") }
        }
        history.entries.append(Entry(id: UUID(), date: Date(), agent: who, lane: lane, action: Self.action(action),
                                     target: Self.target(path: path, command: command), cause: reason.cause, reason: HostLane.redact(sentence)))
        save()
    }
    func entries(_ cause: BlockCause) -> [Entry] { history.entries.filter { $0.cause == cause } }
    func mark(_ cause: BlockCause, build: String) {
        guard build.range(of: #"^[a-zA-Z0-9._-]{1,24}$"#, options: .regularExpression) != nil, NativeBuilder.scrub(build) == build else { return }
        history.fixes[cause.rawValue] = Fix(build: build, count: entries(cause).count)
        save()
    }
    func clear() { history = History(); save() }
}
