import Foundation

/// limits-1: Project reads in one teammate reply.
///
/// A reviewer reads a folder one page at a time, so a reply may make many reads. The bound
/// stops a teammate that never stops asking, and the loop guard stops one that asks for the
/// same page over and over. Neither erases what the teammate wrote: the reply ends normally
/// and names where to resume.
enum ReadLimits {
    /// Reads per reply (the same number Silkwire allows for private-workspace operations).
    static let perReply = 128
    /// The same page may be read twice in a reply; the third ask doesn't run.
    static let repeatLimit = 2

    /// Only reads are guarded. A write (Alexandria page, Workbench card, note proposal) is
    /// never "the same page again": two different edits to one page are both real work.
    static func isGuarded(_ request: NativeProjectReadRequest) -> Bool {
        request.alexandriaWrite == nil && request.featureMutation == nil && request.memoryReplace == nil
            && !["feature_update", "feature_take"].contains(request.action)
    }

    /// One page: the same action, folder, file (or query, artifact, page) and the same lines.
    /// Reading lines 1–100 then 101–200 of one file is two pages.
    static func key(_ request: NativeProjectReadRequest) -> String {
        [request.action, request.folderID ?? "", request.path, String(request.startLine), String(request.lineCount),
         request.query ?? "", request.artifactID ?? "", request.pageID ?? "", String(request.depth)].joined(separator: "\u{1F}")
    }

    /// Plain words for a page: "patch-parts/019.patch lines 1–100".
    static func describe(_ request: NativeProjectReadRequest) -> String {
        describe(action: request.action, path: request.path, query: request.query, artifactID: request.artifactID,
                 startLine: request.startLine, lineCount: request.lineCount)
    }
    private static func describe(action: String, path: String, query: String?, artifactID: String?, startLine: Int, lineCount: Int) -> String {
        let target = !path.isEmpty ? path : (query.map { "“\($0)”" } ?? artifactID ?? "")
        switch action {
        case "read", "artifact", "diff", "alexandria_read":
            let what = target.isEmpty ? action : target
            return what + " lines \(startLine)–\(startLine + max(1, lineCount) - 1)"
        default:
            return target.isEmpty ? action : action + " " + target
        }
    }

    /// Where to resume, from the read that the limit refused (the raw marker text).
    static func resumePoint(_ marker: String) -> String {
        guard marker.hasPrefix("<<READ_PROJECT "), marker.hasSuffix(">>"),
              let data = String(marker.dropFirst(15).dropLast(2)).data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let action = value["action"] as? String else { return "the next file you would read" }
        return describe(action: action, path: value["path"] as? String ?? "", query: value["query"] as? String,
                        artifactID: value["artifactId"] as? String, startLine: value["startLine"] as? Int ?? 1,
                        lineCount: value["lineCount"] as? Int ?? 100)
    }

    /// Sent to the teammate in place of the read that would pass the limit.
    static func limitNote(resume: String) -> String {
        "Nothing ran: this reply has used its \(perReply) Project reads, the most Silkwire allows in one reply. "
            + "Finish your answer now from what you have read; don't request another read. "
            + "End by saying where to resume: the next read you asked for was \(resume)."
    }

    /// Sent to the teammate in place of a page it already read twice in this reply.
    static func repeatNote(_ page: String) -> String {
        "Nothing ran: you already read \(page) twice in this reply. Use what you already have, or read a different page or range."
    }

    /// The line Silkwire adds after a reply that reached the limit. The teammate's text stays.
    static func resumeLine(_ resume: String) -> String {
        "Silkwire: this reply reached its limit of \(perReply) Project reads. Resume at \(resume)."
    }
    static func withResumeLine(_ text: String, resume: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.isEmpty ? "" : trimmed + "\n\n") + resumeLine(resume)
    }
}
