import Foundation

// Timing markers must never change what the code does: same results, same errors, same order.
@main struct PerformanceSignpostTests {
    struct Boom: Error, Equatable { let step: String }
    static func main() {
        var failures = 0, checks = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }

        check(PerformanceSignposts.interval("Test interval") { 41 + 1 } == 42, "an interval returns its body's result")
        do {
            try PerformanceSignposts.interval("Test interval") { throw Boom(step: "body") }
            check(false, "an interval rethrows its body's error")
        } catch { check((error as? Boom) == Boom(step: "body"), "an interval rethrows its body's error") }

        let state = PerformanceSignposts.begin("Test split")
        PerformanceSignposts.end("Test split", state)
        PerformanceSignposts.event("Test event")
        check(true, "begin, end and event can be called without recording")

        var steps: [String] = [], written: Data?
        do {
            try PerformanceSignposts.persist(validate: { steps.append("validate") },
                                             encode: { steps.append("encode"); return Data("library".utf8) },
                                             write: { steps.append("write"); written = $0 })
        } catch { steps.append("unexpected") }
        check(steps == ["validate", "encode", "write"], "a save runs validate, then encode, then write")
        check(written == Data("library".utf8), "the encoded bytes are exactly what gets written")

        for failing in ["validate", "encode", "write"] {
            steps = []; written = nil
            do {
                try PerformanceSignposts.persist(
                    validate: { steps.append("validate"); if failing == "validate" { throw Boom(step: failing) } },
                    encode: { steps.append("encode"); if failing == "encode" { throw Boom(step: failing) }; return Data("x".utf8) },
                    write: { steps.append("write"); if failing == "write" { throw Boom(step: failing) }; written = $0 })
                check(false, "a failed \(failing) is rethrown")
            } catch {
                check((error as? Boom) == Boom(step: failing), "a failed \(failing) is rethrown unchanged")
                let expected = ["validate", "encode", "write"]
                let stopAt = expected.firstIndex(of: failing)! + 1
                check(steps == Array(expected.prefix(stopAt)) && written == nil, "nothing runs or is written after a failed \(failing)")
            }
        }

        // The first-text marker fires once per message, whichever event carries the first text.
        func marks(_ events: [String]) -> Int {
            var marked = false, count = 0
            for text in events where PerformanceSignposts.shouldMarkFirstText(alreadyMarked: marked, text: text) { marked = true; count += 1 }
            return count
        }
        check(marks(["Hello there"]) == 1, "a reply that arrives as one replace marks first text once")
        check(marks(["Hel", "lo", " there"]) == 1, "a streamed reply marks first text once")
        check(marks(["Hello", " there", "Hello there, friend"]) == 1, "replace then delta then replace marks once")
        check(marks(["", "", "Hi"]) == 1, "empty updates don't count as first text; the first real text does")
        check(marks(["", ""]) == 0, "a reply with no text never marks")

        print("PerformanceSignpostTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
