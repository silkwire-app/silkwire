import Foundation

// Date-based version labels for the Update window.
@main struct StagingVersionTests {
    static func main() {
        var failures = 0, checks = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        func identity(_ manifest: String, _ built: Date?) -> StagingInstaller.Identity {
            StagingInstaller.Identity(path: "/tmp/" + manifest, bundleID: "app.silkwire.staging", environment: "staging", revision: String(repeating: String(manifest.prefix(1)), count: 40), sourceStatus: "clean", sourceDigest: "", executableSHA256: manifest, manifestSHA256: manifest, fileCount: 9, signatureValid: true, builtAt: built)
        }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
        let day1 = calendar.date(from: DateComponents(year: 2026, month: 10, day: 26, hour: 9))!
        let day2 = calendar.date(from: DateComponents(year: 2026, month: 10, day: 27, hour: 8))!
        let a = identity("a", day1), b = identity("b", day1.addingTimeInterval(3600)), c = identity("c", day1.addingTimeInterval(7200)), d = identity("d", day2), old = identity("e", nil)
        let labels = StagingVersion.labels([c, old, a, d, b])
        check(StagingVersion.label(a, in: labels) == "2026.10.26.090000" && StagingVersion.label(b, in: labels) == "2026.10.26.100000" && StagingVersion.label(c, in: labels) == "2026.10.26.110000", "builds are named by the day and time they were made")
        check(StagingVersion.label(d, in: labels) == "2026.10.27.080000", "a later day sorts later")
        check(StagingVersion.label(c, in: StagingVersion.labels([c])) == StagingVersion.label(c, in: labels), "a build keeps its name whatever else is listed")
        let names = [a, b, c, d].map { StagingVersion.label($0, in: labels) }
        check(names == names.sorted(), "name order is build order")
        let later = identity("m", day1.addingTimeInterval(30)), withEarlier = StagingVersion.labels([a, later])
        check(StagingVersion.label(later, in: StagingVersion.labels([later])) == StagingVersion.label(later, in: withEarlier) && StagingVersion.label(later, in: withEarlier) != StagingVersion.label(a, in: withEarlier), "builds in the same minute keep their own names when an earlier one is added")
        let twin = identity("t", day1), one = StagingVersion.labels([a, twin]), other = StagingVersion.labels([twin, a])
        check(StagingVersion.label(a, in: one) != StagingVersion.label(twin, in: one), "two different builds in the same second get different names")
        check(one == other, "list order can't swap their names")
        check(StagingVersion.label(old, in: labels) == "Earlier build " + old.shortRevision, "older builds without a build time are labelled plainly")
        let installedCopy = identity("b", day1.addingTimeInterval(3600))
        check(StagingVersion.label(installedCopy, in: StagingVersion.labels([a, b, installedCopy])) == "2026.10.26.100000", "an installed copy shares its build's label")
        print("StagingVersionTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
