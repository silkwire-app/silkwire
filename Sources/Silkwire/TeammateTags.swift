import Foundation

/// Recognizes deliberate display-name tags in a teammate's own prose.
enum TeammateTags {
    struct Match {
        let range: Range<String.Index>
        let seat: String
        let name: String
    }

    private static let inlineLiteral = try! NSRegularExpression(
        pattern: #"(?<!`)(`+)(?!`)[\s\S]*?(?<!`)\1(?!`)|“[^”]*”|«[^»]*»|(?<![\p{L}\p{N}])‘[^’]*’(?![\p{L}\p{N}])|(?<!\\)"(?:\\.|[^"\\])*"|(?<![\p{L}\p{N}\\])'(?:\\.|[^'\\]|'(?=[\p{L}\p{N}]))*'(?![\p{L}\p{N}])|\]\([^\n]*?\)|<[^>\n]+>|(?:https?://|mailto:)[^\s<>]+"#
    )
    private static let historyHeading = try! NSRegularExpression(
        pattern: #"^(?:shared room history|room conversation so far|quoted (?:room )?history|earlier teammate replies|earlier replies|conversation history|quoted (?:transcript|context))(?:\b[^:\n]*)?:"#,
        options: .caseInsensitive
    )

    static func matches(in source: String, names: [String: String]) -> [Match] {
        guard source.contains("@"), !names.isEmpty else { return [] }
        // Ambiguous display names cannot route a turn.
        let byName = Dictionary(grouping: names.keys.sorted(), by: { names[$0]!.lowercased() })
            .compactMapValues { $0.count == 1 ? $0.first : nil }
        let choices = byName.keys.sorted { $0.count == $1.count ? $0 < $1 : $0.count > $1.count }
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        guard !choices.isEmpty, let tag = try? NSRegularExpression(
            pattern: #"(?<![\p{L}\p{M}\p{N}_@/\\])@("# + choices + #")(?![\p{L}\p{M}\p{N}_@-])"#,
            options: .caseInsensitive
        ) else { return [] }

        let prose = proseRanges(in: source)
        return prose.flatMap { passage -> [Match] in
            let range = NSRange(passage, in: source)
            let literalRanges = inlineLiteral.matches(in: source, range: range).map(\.range)
            return tag.matches(in: source, range: range).compactMap { result in
                guard !literalRanges.contains(where: { NSIntersectionRange($0, result.range).length > 0 }),
                      let matched = Range(result.range, in: source),
                      let nameRange = Range(result.range(at: 1), in: source),
                      let seat = byName[source[nameRange].lowercased()], let name = names[seat] else { return nil }
                return Match(range: matched, seat: seat, name: name)
            }
        }
    }

    static func isOwnProse(at index: String.Index, in source: String) -> Bool {
        guard let passage = proseRanges(in: source).first(where: { $0.contains(index) }) else { return false }
        let offset = index.utf16Offset(in: source)
        return !inlineLiteral.matches(in: source, range: NSRange(passage, in: source)).contains {
            // A protocol marker itself starts with <<. An enclosing quote or code span starts earlier.
            $0.range.location < offset && NSLocationInRange(offset, $0.range)
        }
    }

    private static func proseRanges(in source: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = [], start: String.Index?
        var fence: (mark: Character, count: Int)?
        var quotation = false
        var index = source.startIndex
        while index < source.endIndex {
            let end = source[index...].firstIndex(where: \.isNewline) ?? source.endIndex
            let line = source[index..<end]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let mark = trimmed.first
            let run = trimmed.prefix { $0 == mark }.count
            var excluded = false
            if let open = fence {
                excluded = true
                if mark == open.mark, run >= open.count,
                   trimmed.dropFirst(run).allSatisfy(\.isWhitespace) { fence = nil }
            } else if let mark, (mark == "`" || mark == "~"), run >= 3 {
                fence = (mark, run); excluded = true
            } else if trimmed.isEmpty {
                quotation = false
            } else if mark == ">" || historyHeading.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil {
                quotation = true; excluded = true
            } else {
                excluded = quotation || line.hasPrefix("    ") || line.hasPrefix("\t")
            }

            if excluded {
                if let begin = start { ranges.append(begin..<index); start = nil }
            } else if start == nil {
                start = index
            }
            index = end == source.endIndex ? end : source.index(after: end)
        }
        if let start { ranges.append(start..<source.endIndex) }
        return ranges
    }

    /// Keep tags inline and selectable through Markdown parsing. The placeholders
    /// exist only for display, and are replaced with their original display names.
    static func markedText(_ source: String, names: [String: String]) -> (String, [String: String]) {
        let tags = matches(in: source, names: names)
        guard !tags.isEmpty else { return (source, [:]) }
        var prefix = "\u{E000}"
        while source.contains(prefix) { prefix += "\u{E000}" }
        var text = "", cursor = source.startIndex, chips: [String: String] = [:]
        for (index, tag) in tags.enumerated() {
            let placeholder = prefix + String(index) + "\u{E001}"
            text += source[cursor..<tag.range.lowerBound] + placeholder
            chips[placeholder] = tag.name
            cursor = tag.range.upperBound
        }
        text += source[cursor...]
        return (text, chips)
    }
}
