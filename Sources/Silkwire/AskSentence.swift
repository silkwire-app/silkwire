import Foundation

/// The question Silkwire asks: what will happen and what it could touch, in one plain sentence,
/// built only from what its own check found (AskFirstPolicy). Never the teammate's wording, never
/// the command. Where the check can't tell, the question says so.
enum AskSentence {
    static func question(name: String, matches: [AskFirstMatch], request: ComputerRequest, app: String?, restart: ServiceRestart? = nil) -> String {
        if let restart { return "Let \(name) \(restart.act)? It stops working for a moment." }
        var acts: [String] = [], unsure: [String] = []
        for match in matches {
            let custom = !AskFirstPolicy.builtInIDs.contains(match.ruleID)
            for reason in match.reasons {
                let found = custom ? own(match.title, request: request) : act(for: reason, rule: match.ruleID, request: request, app: app)
                if !acts.contains(found.act) { acts.append(found.act) }
                if let doubt = found.unsure, !unsure.contains(doubt) { unsure.append(doubt) }
            }
        }
        let shown = acts.count > 4 ? Array(acts.prefix(3)) + ["\(acts.count - 3) more things listed below"] : acts
        return "Let \(name) \(joined(shown))?" + (unsure.isEmpty ? "" : " Silkwire can't tell " + joined(unsure) + ".") + (doesMore(request, found: matches.reduce(0) { $0 + $1.reasons.count }) ? " The same command also does other things Silkwire can't describe." : "")
    }
    /// Whether the command has more working parts than the check found something to say about. Saying
    /// yes runs all of it, so the question mustn't sound as if the sentence were everything.
    private static func doesMore(_ request: ComputerRequest, found: Int) -> Bool {
        guard let command = request.command else { return false }
        let quiet: Set<String> = ["cd", "echo", "true", "set", "export", "printf", "sleep", "exit", "pwd"]
        return AskFirstPolicy.commands(command).filter { !($0.first.map(quiet.contains) ?? true) }.count > found
    }
    private static func joined(_ parts: [String]) -> String {
        parts.count < 2 ? parts.first ?? "do this" : parts.dropLast().joined(separator: ", ") + " and " + parts.last!
    }
    /// A rule the person added: Silkwire knows it matched, and for its own actions what they do.
    private static func own(_ title: String, request: ComputerRequest) -> (act: String, unsure: String?) {
        switch request.action {
        case .readDatabase: return ("look something up in the database \(short(request.path ?? "")), which your rule “\(title)” covers", nil)
        case .checkApp: return ("check which Silkwire app is installed, which your rule “\(title)” covers", nil)
        case .scratch: return (request.scratchState == "clear" ? "clear its own scratch folders, which your rule “\(title)” covers" : "make a scratch folder, which your rule “\(title)” covers", nil)
        case .read: return ("read the file \(place(request.path ?? "")), which your rule “\(title)” covers", nil)
        case .write: return ("save the file \(place(request.path ?? "")), which your rule “\(title)” covers", nil)
        case .shell: return ("do something your rule “\(title)” covers", "exactly what this command will do")
        default: return ("do something your rule “\(title)” covers", "what this step will lead to")
        }
    }
    private static func act(for reason: String, rule: String, request: ComputerRequest, app: String?) -> (act: String, unsure: String?) {
        func starts(_ text: String) -> Bool { reason.hasPrefix(text) }
        let screen = [.click, .doubleClick, .rightClick, .drag, .type, .key].contains(request.action)
        switch rule {
        case AskFirstPolicy.credentials:
            if screen || starts("Targets") { return ("use \(app ?? request.app ?? "a password manager"), where passwords and keys are kept", nil) }
            return ("open saved passwords or keys", "whether it only reads them or also changes them")
        case AskFirstPolicy.stableSilkwire:
            if starts("Quits") { return ("quit or open your everyday Silkwire app", nil) }
            if starts("Promotes") || starts("Installs") { return ("install over your everyday Silkwire app", nil) }
            if request.action == .read { return ("read a file that belongs to your everyday Silkwire app", nil) }
            if request.action == .write { return ("change a file that belongs to your everyday Silkwire app", nil) }
            if starts("Targets") { return ("use your everyday Silkwire app", nil) }
            return ("get into your everyday Silkwire app, its library or its backups", "whether it only looks or also changes something")
        case AskFirstPolicy.messages:
            if screen { return ("\(verb(request)) in \(app ?? "a mail or messaging app"), which could send a message from you", nil) }
            return ("send an email or message", "who it goes to")
        case AskFirstPolicy.purchases:
            if starts("The text looks like") { return ("type what looks like a payment card number", nil) }
            if screen { return ("\(verb(request)) in \(app ?? "a checkout page"), which could buy something with your money", nil) }
            return ("buy something with your money", "how much it costs")
        case AskFirstPolicy.deleting:
            if starts("Moves Finder") { return ("move things in Finder to the Trash, or empty it", "which ones") }
            if starts("Replaces") { return ("replace the file \(place(request.path ?? ""))", nil) }
            if starts("rsync") { return ("copy files over and delete what isn't in the copy", "which files would be deleted") }
            if starts("Erases") { return ("erase a whole disk", nil) }
            if starts("Deletes files chosen") { return ("delete files picked while it runs", "which files or where they are") }
            if starts("Deletes a path") { return ("delete something", "which file or folder it is") }
            if reason.hasSuffix("after changing to a folder Silkwire cannot resolve.") { return ("delete “\(short(deleted(reason, " after changing to a folder Silkwire cannot resolve.")))”", "which folder that is in") }
            if starts("Deletes") { return ("delete \(place(deleted(reason, " outside your project folders.")))", nil) }
            return ("delete files outside your project folders", "which ones")
        case AskFirstPolicy.githubProtected:
            if starts("Merges") { return ("merge a finished change on GitHub, usually into the main version", nil) }
            if starts("Deletes a GitHub repository") { return ("delete a whole repository from GitHub", nil) }
            if starts("Deletes a GitHub release") { return ("delete a release from GitHub", nil) }
            if starts("Force") { return ("overwrite shared history on GitHub", nil) }
            if starts("Pushes directly") { return ("put changes straight into the main version on GitHub", nil) }
            return (starts("Deletes a remote") ? "delete a branch from GitHub" : "delete a branch in a project", nil)
        case AskFirstPolicy.serverOps:
            if starts("Runs a database client") { return ("open a database", "whether it only reads or also changes data") }
            if starts("Runs a deploy") { return ("put a new version on a server", "everything it changes there") }
            if reason.contains("/etc") { return ("change a server's settings", nil) }
            if starts("Restarts or removes a container") || starts("Changes running containers") { return ("restart, stop or remove a running service", "which of those, or what else it affects") }
            return ("start, stop or restart a service", "what else that affects")
        default: return ("do something on your ask-first list", "what it will do")
        }
    }
    private static func verb(_ request: ComputerRequest) -> String {
        switch request.action { case .type: return "type"; case .key: return "press keys"; case .drag: return "drag something"; default: return "click" }
    }
    private static func deleted(_ reason: String, _ tail: String) -> String { String(reason.dropFirst("Deletes ".count).dropLast(tail.count)) }
    private static func short(_ path: String) -> String { clean((path as NSString).lastPathComponent) }
    /// “old-tests from your Documents folder”. Only the end of a path and the folder it is in.
    static func place(_ raw: String, home: String = NSHomeDirectory()) -> String {
        let path = (ComputerRequest.expand(raw, home: home) as NSString).standardizingPath
        let name = short(path), parent = (path as NSString).deletingLastPathComponent
        guard path.hasPrefix("/") else { return "“\(clean(raw))”" }
        if path == home { return "your whole home folder" }
        if path == "/" { return "this whole disk" }
        if name.contains("*") || name.contains("?") || name.contains("[") { return "everything named “\(name)” in " + folder(parent, home: home) }
        return "“\(name)” in " + folder(parent, home: home)
    }
    private static func folder(_ path: String, home: String) -> String {
        if path == home { return "your home folder" }
        if ["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp"].contains(path) { return "the Mac's temporary folder" }
        if path == "/" { return "the top of this disk" }
        if (path as NSString).deletingLastPathComponent == home { return "your \(short(path)) folder" }
        let top = path.hasPrefix(home + "/") ? path.dropFirst(home.count + 1).split(separator: "/").first.map { "your \($0) folder" } : path.hasPrefix("/tmp/") || path.hasPrefix("/private/tmp/") ? "the Mac's temporary folder" : path
        let inside = "the folder “\(short(path))”"
        return top.map { $0 == path ? inside : inside + " inside " + clean($0) } ?? inside
    }
    /// A file's name is the teammate's to choose: one line, plain characters, no closing quote, short.
    private static func clean(_ text: String) -> String {
        let kept = String(String.UnicodeScalarView(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) && $0.properties.generalCategory != .format && !"“”?".unicodeScalars.contains($0) }))
        return kept.count > 60 ? kept.prefix(40) + "…" + kept.suffix(16) : kept
    }
}
