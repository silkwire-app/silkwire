import Foundation

// A long reply lands below what was said while it worked, stamped with when its words arrived.
@main struct ReplyPlacementTests {
    static var failures = 0
    static func check(_ pass: Bool, _ label: String) {
        if !pass { failures += 1 }
        print((pass ? "PASS " : "FAIL ") + label)
    }
    static let names: Set<String> = ["Eve", "Claude", "Codex"]
    static func row(_ author: String, _ text: String, _ state: String) -> Message { Message(author: author, text: text, state: state, requestId: "r") }
    static func main() {
        let then = Date(timeIntervalSince1970: 1000), now = Date(timeIntervalSince1970: 5000)
        var waited = [row("Jason", "Go", "sent"), row("Claude", "Done", "streaming"), row("Jason", "Next", "sent"), row("Background job", "Finished", "completed")]
        waited[1].createdAt = then
        TranscriptFlow.placeFirstWords(&waited, at: 1, agentNames: names, now: now)
        check(waited.map(\.text) == ["Go", "Next", "Finished", "Done"], "a long reply lands below everything said while it worked")
        check(waited.last?.createdAt == now, "it shows the time its words arrived")

        var quick = [row("Jason", "Go", "sent"), row("Claude", "Hi", "streaming")]
        TranscriptFlow.placeFirstWords(&quick, at: 1, agentNames: names, now: now)
        check(quick.map(\.text) == ["Go", "Hi"] && quick[1].createdAt == now, "a reply already at the bottom stays there")

        var team = [row("Jason", "Go", "sent"), row("Claude", "Hi", "streaming"), row("Eve", "", "queued"), row("Codex", "", "streaming")]
        TranscriptFlow.placeFirstWords(&team, at: 1, agentNames: names, now: now)
        check(team.map(\.author) == ["Jason", "Claude", "Eve", "Codex"], "teammates who have not spoken yet do not count as newer")

        var blank = [row("Claude", "   ", "streaming"), row("Jason", "Next", "sent")]
        blank[0].createdAt = then
        TranscriptFlow.placeFirstWords(&blank, at: 0, agentNames: names, now: now)
        check(blank[0].author == "Claude" && blank[0].createdAt == then, "no words yet, no move")

        var edge = [row("Claude", "Hi", "streaming")]
        TranscriptFlow.placeFirstWords(&edge, at: 3, agentNames: names, now: now)
        check(edge.count == 1, "a stale position changes nothing")
        print(failures == 0 ? "ReplyPlacementTests: all passed" : "ReplyPlacementTests: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
