import Foundation
import CryptoKit

// Scripts/sign-staging.swift and build.swift --sign-identity, checked without any certificate of
// Jason's: plan text, the read-only check against ad-hoc fixtures, every refusal, and the
// Developer ID requirement evaluated by codesign against real Developer ID apps already on this
// Mac (other companies' apps, only read). No check here signs with an identity, so none reads
// the Keychain; the real signing path needs Jason's certificate and is checked by hand
// (handoffs/cc1/permissions-survive-2/RECEIPT.md).
@main struct StagingSigningTests {
    static var failures = 0, passes = 0
    static func check(_ ok: Bool, _ name: String, _ detail: String = "") {
        if ok { passes += 1; print("PASS " + name) } else { failures += 1; print("FAIL " + name + (detail.isEmpty ? "" : "\n  " + detail.replacingOccurrences(of: "\n", with: "\n  "))) }
    }
    static let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    /// $TMPDIR, as the sealed launcher sets it; FileManager's own temporary folder is outside the sandbox.
    static let temporary = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(), isDirectory: true).resolvingSymlinksInPath()
    static let scratch = temporary.appendingPathComponent("staging-signing-" + UUID().uuidString)
    static let modules = temporary.appendingPathComponent("script-modules").path

    static func run(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let job = Process(), pipe = Pipe()
        job.executableURL = URL(fileURLWithPath: executable); job.arguments = arguments
        job.currentDirectoryURL = root; job.standardOutput = pipe; job.standardError = pipe
        do { try job.run() } catch { return (-1, "could not run: \(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); job.waitUntilExit()
        return (job.terminationStatus, String(decoding: data, as: UTF8.self))
    }
    static func sign(_ arguments: [String]) -> (status: Int32, output: String) { run(compiled["sign-staging"]!, arguments) }
    static func build(_ arguments: [String]) -> (status: Int32, output: String) { run(compiled["build"]!, arguments) }
    /// Each script compiled once with the selected Apple toolchain. /usr/bin/swift is an xcrun
    /// shim, and xcrun cannot run inside the sealed launcher's sandbox.
    static var compiled: [String: String] = [:]
    static func compileScripts() -> Bool {
        let files = FileManager.default
        let selected = URL(fileURLWithPath: "/var/db/xcode_select_link").resolvingSymlinksInPath()
        let developer = files.fileExists(atPath: selected.path) ? selected : URL(fileURLWithPath: "/Library/Developer/CommandLineTools")
        guard let (compiler, sdk) = [("Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc", "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"), ("usr/bin/swiftc", "SDKs/MacOSX.sdk")]
            .map({ (developer.appendingPathComponent($0.0).path, developer.appendingPathComponent($0.1).path) })
            .first(where: { files.isExecutableFile(atPath: $0.0) && files.fileExists(atPath: $0.1) }) else { print("FAIL no Apple Swift compiler"); return false }
        try? files.createDirectory(at: scratch, withIntermediateDirectories: true)
        for name in ["sign-staging", "build"] {
            let binary = scratch.appendingPathComponent(name).path
            let result = run(compiler, ["-sdk", sdk, "-module-cache-path", modules] + (SigningTestSandbox.isSandboxed ? ["-disable-sandbox"] : [])
                             + [root.appendingPathComponent("Scripts/\(name).swift").path, "-o", binary])
            guard result.status == 0 else { print("FAIL compile Scripts/\(name).swift\n" + result.output); return false }
            compiled[name] = binary
        }
        return true
    }

    /// A Staging-shaped bundle: Info.plist, an executable and the helper, both copies of this
    /// test binary, ad-hoc signed like today's builds.
    static func fixture(_ name: String, bundleID: String = "app.silkwire.staging", environment: String? = "staging", remoteTest: Bool = false, helper: Bool = true) throws -> URL {
        let files = FileManager.default
        let app = scratch.appendingPathComponent(name + "/Silkwire Staging.app")
        try files.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try files.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleExecutable": "Silkwire", "CFBundlePackageType": "APPL", "CFBundleName": "Silkwire Staging"]
        if let environment { info["SilkwireEnvironment"] = environment }
        if remoteTest { info["SilkwireRemoteTestLibrary"] = "/nonexistent" }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try "resource".write(to: app.appendingPathComponent("Contents/Resources/note.txt"), atomically: true, encoding: .utf8)
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        try files.copyItem(at: me, to: app.appendingPathComponent("Contents/MacOS/Silkwire"))
        if helper {
            try files.createDirectory(at: app.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
            let path = app.appendingPathComponent("Contents/Helpers/silkwire-staging-installer")
            try files.copyItem(at: me, to: path)
            _ = run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", path.path])
        }
        _ = run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", app.path])
        return app
    }
    static func manifest(_ app: URL) -> [String: String] {
        var result: [String: String] = [:]
        let walk = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)
        while let file = walk?.nextObject() as? URL {
            if let data = try? Data(contentsOf: file) { result[file.path] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        }
        return result
    }

    /// A Developer ID-signed app to evaluate the requirement against: its path, identifier and Team ID.
    struct Reference { let path: String, identifier: String, team: String }
    /// Real Developer ID apps, read-only: first output/signing-references/ (the sealed launcher can
    /// read only this checkout, so a run there needs one copied in), then /Applications.
    static func developerIDReferences() -> [Reference] {
        let files = FileManager.default
        var found: [Reference] = []
        for folder in [root.appendingPathComponent("output/signing-references").path, "/Applications"] {
            guard let names = try? files.contentsOfDirectory(atPath: folder) else { continue }
            for name in names.sorted() where name.hasSuffix(".app") {
                let path = folder + "/" + name
                let lines = run("/usr/bin/codesign", ["-d", "--verbose=2", path]).output.split(separator: "\n").map(String.init)
                guard let identifier = lines.first(where: { $0.hasPrefix("Identifier=") }).map({ String($0.dropFirst("Identifier=".count)) }),
                      let team = lines.first(where: { $0.hasPrefix("TeamIdentifier=") }).map({ String($0.dropFirst("TeamIdentifier=".count)) }),
                      team.range(of: "\\A[A-Z0-9]{10}\\z", options: .regularExpression) != nil,
                      let authority = lines.first(where: { $0.hasPrefix("Authority=") }), authority.hasPrefix("Authority=Developer ID Application: ") else { continue }
                // Not verified here (that reads every file of every app); valid(_:) verifies only the ones used.
                found.append(Reference(path: path, identifier: identifier, team: team))
            }
            if !found.isEmpty && folder != "/Applications" { break } // copied references are enough
        }
        return found
    }
    /// An app whose own signature is intact (some installed apps were changed after signing and fail it).
    static var validity: [String: Bool] = [:]
    static func valid(_ reference: Reference) -> Bool {
        if let known = validity[reference.path] { return known }
        let ok = run("/usr/bin/codesign", ["--verify", "--strict", reference.path]).status == 0
        validity[reference.path] = ok
        return ok
    }
    /// codesign --verify -R, as TCC checks a saved requirement against the code it is shown: 0 meets it, 3 does not.
    static func meets(_ requirement: String, _ path: String) -> Int32 { run("/usr/bin/codesign", ["--verify", "--strict", "-R", "=" + requirement, path]).status }

    static func main() throws {
        setbuf(stdout, nil)
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("Scripts/sign-staging.swift").path) else { print("FAIL run from the repository root"); exit(1) }
        defer { try? FileManager.default.removeItem(at: scratch) }
        guard compileScripts() else { exit(1) }
        let team = "ABCDE12345", otherTeam = "Z9Z9Z9Z9Z9"
        let name = "Developer ID Application: Example Person (\(team))"
        let pin = "0123456789ABCDEF0123456789ABCDEF01234567", otherPin = "FEDCBA9876543210FEDCBA9876543210FEDCBA98"
        func developerID(_ identifier: String, _ team: String) -> String {
            "identifier \"\(identifier)\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"\(team)\""
        }
        let appRequirement = "designated => " + developerID("app.silkwire.staging", team)
        let helperRequirement = "designated => " + developerID("silkwire-staging-installer", team)
        let teamArgument = "--team-id=" + team

        let staging = try fixture("staging")
        let untouched = manifest(staging)

        // 1. The plan names Apple's Developer ID requirement with the Team ID, inner code first, and signs nothing.
        let plan = sign(["--identity=" + name, teamArgument, "--plan", staging.path])
        check(plan.status == 0, "plan exits 0", plan.output)
        check(plan.output.split(separator: "\n").contains(Substring("Requirement the app will carry:    " + appRequirement)), "plan: app requirement is identifier + Apple anchor + Developer ID + Team ID", plan.output)
        check(plan.output.split(separator: "\n").contains(Substring("Requirement the helper will carry: " + helperRequirement)), "plan: helper requirement is its identifier + the same Developer ID team", plan.output)
        let lines = plan.output.split(separator: "\n").map(String.init)
        let helperLine = lines.firstIndex { $0.hasPrefix("/usr/bin/codesign --force --sign '\(name)' --timestamp=none --identifier silkwire-staging-installer --requirements") && $0.hasSuffix("/Contents/Helpers/silkwire-staging-installer'") }
        let appLine = lines.firstIndex { $0.hasPrefix("/usr/bin/codesign --force --sign '\(name)' --timestamp=none --identifier app.silkwire.staging --requirements") && $0.hasSuffix("Silkwire Staging.app'") }
        check(helperLine != nil && appLine != nil && helperLine! < appLine!, "plan: helper signed before the app, both with the Developer ID name and --timestamp=none", plan.output)
        check(!plan.output.contains("--sign -"), "plan: no ad-hoc step")
        check(plan.output.contains("Nothing signed; no Keychain item read."), "plan says nothing was signed")
        let bySHA = sign(["--identity=" + "0123456789abcdef0123456789ABCDEF01234567", teamArgument, "--plan", staging.path])
        check(bySHA.status == 0 && bySHA.output.contains("--sign \(pin) --timestamp=none"), "plan: a SHA-1 identity is passed to codesign in capitals", bySHA.output)

        // 2. Renewal: the requirement names no certificate. Two different certificates of the
        //    team (two SHA-1s, or a name) give the same requirement, and none contains a hash.
        let renewed = sign(["--identity=" + otherPin, teamArgument, "--plan", staging.path])
        func requirementLines(_ output: String) -> [String] { output.split(separator: "\n").map(String.init).filter { $0.hasPrefix("Requirement the ") } }
        check(requirementLines(plan.output).count == 2 && requirementLines(plan.output) == requirementLines(bySHA.output) && requirementLines(bySHA.output) == requirementLines(renewed.output),
              "renewal: a name, one SHA-1 and another SHA-1 give the same two requirements", plan.output + bySHA.output + renewed.output)
        check(requirementLines(plan.output + renewed.output).allSatisfy { !$0.contains("H\"") && !$0.contains("cdhash") && !$0.lowercased().contains(pin.lowercased()) && !$0.lowercased().contains(otherPin.lowercased()) },
              "renewal: no certificate or code hash in either requirement")

        // 3. Rejection 1, an ad-hoc build: the read-only check refuses today's ad-hoc build, naming why.
        let adhoc = sign([teamArgument, "--check", staging.path])
        check(adhoc.status == 2, "reject ad-hoc: check exits 2", adhoc.output)
        check(adhoc.output.contains("Silkwire Staging.app: requirement is # designated => cdhash H\""), "reject ad-hoc: its requirement is only a code hash", adhoc.output)
        check(adhoc.output.contains("Silkwire Staging.app: ad-hoc signature") && adhoc.output.contains("silkwire-staging-installer: ad-hoc signature"), "reject ad-hoc: names both ad-hoc pieces", adhoc.output)
        check(adhoc.output.contains("Silkwire Staging.app: TeamIdentifier=not set, not \(team)") && adhoc.output.contains("Silkwire Staging.app: does not satisfy the Developer ID requirement for \(team)"), "reject ad-hoc: no Team ID, requirement not met", adhoc.output)
        check(meets(developerID("app.silkwire.staging", team), staging.path) == 3, "reject ad-hoc: codesign -R says the ad-hoc app does not meet the requirement (exit 3)")

        // 4. Carrying the right requirement text is not enough: ad-hoc code does not meet it.
        //    (Also proves the check compares codesign's text through csreq: the carried text is accepted as text.)
        let carried = try fixture("carried")
        let helperPath = carried.appendingPathComponent("Contents/Helpers/silkwire-staging-installer").path
        _ = run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", "--identifier", "silkwire-staging-installer", "--requirements", "=" + helperRequirement, helperPath])
        _ = run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", "--identifier", "app.silkwire.staging", "--requirements", "=" + appRequirement, carried.path])
        let shown = run("/usr/bin/codesign", ["-d", "-r-", carried.path]).output
        check(shown.contains("certificate leaf[subject.OU] = \(team)") && shown.contains("identifier \"app.silkwire.staging\" and anchor apple generic"), "fixture: ad-hoc app carries the Developer ID requirement text", shown)
        let fooled = sign([teamArgument, "--check", carried.path])
        check(fooled.status == 2, "check: Developer ID text on ad-hoc code is still refused", fooled.output)
        check(fooled.output.contains("Silkwire Staging.app: does not satisfy the Developer ID requirement for \(team)") && fooled.output.contains("Silkwire Staging.app: ad-hoc signature"), "check: says the code does not meet the requirement", fooled.output)
        check(!fooled.output.contains("Silkwire Staging.app: requirement is"), "check: the carried text itself matched codesign's form", fooled.output)

        // 5. Rejections 2 and 3 against real Developer ID code. The requirement is the plan's own
        //    line; for the other-team case only its identifier is swapped for the app's.
        let references = developerIDReferences()
        if let reference = references.first(where: valid) {
            print("INFO Developer ID reference: \(reference.path) (\(reference.identifier), team \(reference.team)); \(references.count) found")
            let theirs = sign(["--identity=Developer ID Application: Someone (\(reference.team))", "--team-id=" + reference.team, "--plan", staging.path])
            let planned = requirementLines(theirs.output).first.map { String($0.dropFirst("Requirement the app will carry:    designated => ".count)) } ?? "(none)"
            check(planned == developerID("app.silkwire.staging", reference.team), "reference: the plan gives the Developer ID requirement for \(reference.team)", theirs.output)
            let swapped = planned.replacingOccurrences(of: "identifier \"app.silkwire.staging\"", with: "identifier \"\(reference.identifier)\"")
            check(meets(swapped, reference.path) == 0, "control: the same requirement, with the app's own identifier and team, accepts real Developer ID code (\(reference.identifier))")
            let otherTeamRequirement = swapped.replacingOccurrences(of: "= \"\(reference.team)\"", with: "= \"\(otherTeam)\"")
            check(otherTeamRequirement != swapped && meets(otherTeamRequirement, reference.path) == 3, "reject a different Team ID: \(reference.identifier) by \(reference.team) fails the requirement for team \(otherTeam) (exit 3)")
            check(meets(planned, reference.path) == 3, "reject the same Team ID with a different bundle ID: \(reference.identifier) by \(reference.team) fails the Staging requirement for \(reference.team) (exit 3)")
            let teams = Dictionary(grouping: references, by: \.team)
            if let pair = teams.values.sorted(by: { $0[0].path < $1[0].path }).lazy.map({ $0.filter(valid) }).first(where: { Set($0.map(\.identifier)).count >= 2 }) {
                let a = pair[0], b = pair.first { $0.identifier != a.identifier }!
                print("INFO same-team pair: \(a.path) and \(b.path)")
                let forA = developerID(a.identifier, a.team), forB = developerID(b.identifier, b.team)
                check(meets(forA, a.path) == 0 && meets(forB, b.path) == 0 && meets(forA, b.path) == 3 && meets(forB, a.path) == 3,
                      "reject the same Team ID with a different bundle ID, both real: \(a.identifier) and \(b.identifier) by \(a.team) each meet only their own")
            } else { print("SKIP same-team pair: no two valid Developer ID apps of one team with different identifiers are readable here") }
        } else {
            check(false, "a real Developer ID app to check the requirement against", "None readable. Copy one into output/signing-references/ (ditto keeps its signature) or run where /Applications is readable.")
        }

        // 6. Refusals before anything is signed.
        let refusals: [([String], String)] = [(["--identity=Silkwire Staging Signing", teamArgument, "--plan", staging.path], "a self-signed certificate name"),
                                   (["--identity=-", teamArgument, "--plan", staging.path], "ad-hoc (-)"),
                                   (["--identity=Apple Development: Example Person (\(team))", teamArgument, "--plan", staging.path], "an Apple Development certificate"),
                                   (["--identity=Developer ID Installer: Example Person (\(team))", teamArgument, "--plan", staging.path], "a Developer ID Installer certificate"),
                                   (["--identity=Developer ID Application: Example Person (\(otherTeam))", teamArgument, "--plan", staging.path], "a Developer ID name of another team"),
                                   (["--identity=" + String(pin.dropLast()), teamArgument, "--plan", staging.path], "39 hex digits"),
                                   ([teamArgument, "--plan", staging.path], "a plan with no identity"),
                                   ([teamArgument, staging.path], "signing with no identity"),
                                   (["--identity=" + name, "--plan", staging.path], "no Team ID"),
                                   ([ "--check", staging.path], "a check with no Team ID"),
                                   (["--identity=" + name, "--team-id=abcde12345", "--plan", staging.path], "a lowercase Team ID"),
                                   (["--identity=" + name, "--team-id=ABCDE1234", "--plan", staging.path], "a 9-character Team ID"),
                                   (["--identity=" + name, teamArgument, "--team-id=" + otherTeam, "--plan", staging.path], "two Team IDs"),
                                   (["--identity=" + pin, "--identity=" + pin, teamArgument, "--plan", staging.path], "two identities"),
                                   (["--identity=" + name, teamArgument, "--plan", "--check", staging.path], "--plan with --check"),
                                   (["--identity=" + name, teamArgument, "--deep", staging.path], "an unknown option"),
                                   (["--identity=" + name, teamArgument, "--plan"], "no app")]
        for (arguments, label) in refusals {
            let result = sign(arguments)
            check(result.status == 64 && result.output.contains("Nothing signed"), "refuses \(label) (exit 64)", "exit \(result.status): \(result.output)")
        }
        let preview = try fixture("preview", bundleID: "app.silkwire.native.preview", environment: nil)
        let remote = try fixture("remote", remoteTest: true)
        let noHelper = try fixture("nohelper", helper: false)
        let link = scratch.appendingPathComponent("link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: staging)
        for (app, label) in [(preview, "a Preview bundle"), (remote, "the private remote-test app"), (noHelper, "a bundle without the helper"), (link, "a link to the app")] {
            for mode in ["--plan", "--check", nil] as [String?] {
                if mode == nil && !SigningTestSandbox.isSandboxed { continue } // never reach codesign --sign outside the sandbox
                let result = sign(["--identity=" + name, teamArgument] + (mode.map { [$0] } ?? []) + [app.path])
                check(result.status == 1 && result.output.contains("Nothing signed"), "refuses \(label) \(mode ?? "(sign)")", "exit \(result.status): \(result.output)")
            }
        }

        // 7. Signing mode never runs in a sandbox, so a sandboxed builder cannot reach the key.
        if SigningTestSandbox.isSandboxed {
            let boxed = sign(["--identity=" + name, teamArgument, staging.path])
            check(boxed.status == 77 && boxed.output.contains("never runs in a sandbox"), "sign mode refuses inside a sandbox (exit 77)", "exit \(boxed.status): \(boxed.output)")
        } else { print("SKIP sign mode in a sandbox: this run is not sandboxed, and signing would search the Keychain") }
        check(manifest(staging) == untouched, "plan, check and refusals left the app byte-for-byte unchanged")

        // 8. build.swift refuses a bad --sign-identity or --sign-team-id before compiling anything.
        let buildRefusals: [([String], String, String)] = [(["--sign-identity=" + name, "--sign-team-id=" + team], "only for --staging", "without --staging"),
                                           (["--preview", "--sign-identity=" + name, "--sign-team-id=" + team], "only for --staging", "with --preview"),
                                           (["--staging", "--remote-test", "--sign-identity=" + name, "--sign-team-id=" + team], "only for --staging (not --remote-test)", "with --remote-test"),
                                           (["--staging", "--sign-identity=" + name], "needs --sign-team-id", "without --sign-team-id"),
                                           (["--staging", "--sign-team-id=" + team], "--sign-team-id needs --sign-identity", "--sign-team-id alone"),
                                           (["--staging", "--sign-identity=" + name, "--sign-team-id=abcde12345"], "needs --sign-team-id", "with a lowercase Team ID"),
                                           (["--staging", "--sign-identity=Silkwire Staging Signing", "--sign-team-id=" + team], "Developer ID Application certificate", "with a self-signed name"),
                                           (["--staging", "--sign-identity=Apple Development: Example Person (\(team))", "--sign-team-id=" + team], "Developer ID Application certificate", "with an Apple Development name"),
                                           (["--staging", "--sign-identity=" + name, "--sign-team-id=" + otherTeam], "another team", "for another team")]
        for (arguments, expect, label) in buildRefusals {
            let result = build(arguments)
            check(result.status == 1 && result.output.contains(expect) && result.output.contains("Nothing built"), "build.swift refuses --sign-identity \(label)", "exit \(result.status): \(result.output)")
        }
        if SigningTestSandbox.isSandboxed {
            let result = build(["--staging", "--sign-identity=" + name, "--sign-team-id=" + team])
            check(result.status == 77 && result.output.contains("never runs in a sandbox"), "build.swift refuses --sign-identity inside a sandbox (exit 77)", "exit \(result.status): \(result.output)")
        }

        // 9. Without the flag the build signs exactly as before: ad-hoc, then verify.
        let source = (try? String(contentsOf: root.appendingPathComponent("Scripts/build.swift"), encoding: .utf8)) ?? ""
        check(source.contains("try run(\"/usr/bin/codesign\", [\"--force\", \"--sign\", \"-\", \"--timestamp=none\", app.path])"), "build.swift: default app signing is still ad-hoc")
        check(source.contains("if let signIdentity, let signTeam {\n        // Re-sign helper and app with Developer ID"), "build.swift: Developer ID is used only when named")

        print("\(passes) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}

enum SigningTestSandbox {
    static var isSandboxed: Bool {
        guard let library = dlopen("/usr/lib/system/libsystem_sandbox.dylib", RTLD_LAZY) else { return false }
        defer { dlclose(library) }
        guard let symbol = dlsym(library, "sandbox_check") else { return false }
        let check = unsafeBitCast(symbol, to: (@convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32).self)
        return check(getpid(), nil, 0) == 1
    }
}
