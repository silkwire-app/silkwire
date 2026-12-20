#!/usr/bin/env swift
import Foundation
import CryptoKit

// Signs a built "Silkwire Staging.app" with Jason's Developer ID Application certificate, so
// macOS keeps Screen Recording and Accessibility across Staging updates.
//
// Why: an ad-hoc signature ("--sign -") has no signer. Its designated requirement is only the
// build's own code hash (cdhash H"…"), and every build has a different one. macOS saves that
// requirement when Jason grants a permission, so the next build no longer matches it.
// Signed with Developer ID, every build carries the same requirement, Apple's own form for
// Developer ID apps:
//     identifier "app.silkwire.staging" and anchor apple generic
//       and certificate 1[field.1.2.840.113635.100.6.2.6]       (intermediate: Apple's Developer ID CA)
//       and certificate leaf[field.1.2.840.113635.100.6.1.13]   (leaf: a Developer ID Application certificate)
//       and certificate leaf[subject.OU] = <Team ID>            (leaf: issued to Jason's team)
// It names no certificate hash, so a renewed or reissued Developer ID certificate for the same
// team still meets it, and the grants stay.
//
// Usage:
//   swift Scripts/sign-staging.swift --identity=<id> --team-id=<TEAMID> --plan  <Silkwire Staging.app>   print only; runs no codesign
//   swift Scripts/sign-staging.swift                 --team-id=<TEAMID> --check <Silkwire Staging.app>   read-only: is the app signed this way?
//   swift Scripts/sign-staging.swift --identity=<id> --team-id=<TEAMID>         <Silkwire Staging.app>   sign in place, then check
//
// <id> picks the certificate in the login keychain: either its full name,
// "Developer ID Application: <Name> (<TEAMID>)", or its SHA-1 (40 hex digits). The name stays
// the same when Apple renews the certificate; the SHA-1 does not, but neither one is part of the
// requirement. A name's Team ID must equal --team-id. Signing uses the private key in Jason's
// login keychain, so it runs only in Jason's own session and never inside a sandbox. --plan and
// --check read no Keychain item.

// The app says which edition it is (Info.plist SilkwireEdition). Silkwire Beta signs as
// app.silkwire.mac with its silkwire-update-helper; Staging as before.
var staging = "app.silkwire.staging"
var helperName = "silkwire-staging-installer"
var betaEdition = false
let arguments = Array(CommandLine.arguments.dropFirst())
func fail(_ message: String, _ code: Int32 = 1) -> Never { fputs(message + "\n", stderr); exit(code) }
func matches(_ text: String, _ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }

let planOnly = arguments.contains("--plan"), checkOnly = arguments.contains("--check")
let identityArguments = arguments.filter { $0.hasPrefix("--identity=") }
let teamArguments = arguments.filter { $0.hasPrefix("--team-id=") }
let paths = arguments.filter { !$0.hasPrefix("--") }
let unknown = arguments.filter { $0.hasPrefix("--") && !$0.hasPrefix("--identity=") && !$0.hasPrefix("--team-id=") && $0 != "--plan" && $0 != "--check" }
guard unknown.isEmpty else { fail("Unknown option \(unknown[0]). Nothing signed.", 64) }
guard !(planOnly && checkOnly) else { fail("Choose --plan or --check, not both. Nothing signed.", 64) }
guard teamArguments.count == 1 else { fail("Give Jason's Team ID once, as --team-id=<10 letters and digits>. Nothing signed.", 64) }
let team = String(teamArguments[0].dropFirst("--team-id=".count))
guard matches(team, "\\A[A-Z0-9]{10}\\z") else { fail("--team-id takes the 10-character Team ID, in capitals (Membership details on developer.apple.com). Nothing signed.", 64) }
guard identityArguments.count <= 1 else { fail("Give the signing certificate once. Nothing signed.", 64) }
let identity = identityArguments.first.map { String($0.dropFirst("--identity=".count)) }
if !checkOnly && identity == nil { fail("Give the signing certificate, as --identity=\"Developer ID Application: <Name> (<TEAMID>)\" or its SHA-1. Nothing signed.", 64) }
if let identity {
    if matches(identity, "\\A[0-9A-Fa-f]{40}\\z") {
        // A SHA-1 picks one exact certificate. What kind it is shows only after signing, where the check refuses anything but Developer ID.
    } else if matches(identity, "\\ADeveloper ID Application: .+ \\([A-Z0-9]{10}\\)\\z") {
        guard identity.hasSuffix("(" + team + ")") else { fail("The certificate \"\(identity)\" is for another team than --team-id=\(team). Nothing signed.", 64) }
    } else {
        fail("--identity takes a Developer ID Application certificate: its full name, \"Developer ID Application: <Name> (<TEAMID>)\", or its SHA-1. Ad-hoc, Apple Development, Developer ID Installer and self-signed certificates are refused. Nothing signed.", 64)
    }
}
let signer = identity.map { matches($0, "\\A[0-9A-Fa-f]{40}\\z") ? $0.uppercased() : $0 }
guard paths.count == 1 else { fail("Name exactly one Silkwire Beta.app or Silkwire Staging.app. Nothing signed.", 64) }
let app = URL(fileURLWithPath: paths[0]).standardizedFileURL
if let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
   let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
   info["SilkwireEdition"] as? String == "beta" {
    staging = "app.silkwire.mac"; helperName = "silkwire-update-helper"; betaEdition = true
}
let helper = app.appendingPathComponent("Contents/Helpers/" + helperName)
let executable = app.appendingPathComponent("Contents/MacOS/Silkwire")

/// The requirement each piece carries: Apple's Developer ID form, with the Team ID and no certificate hash.
func requirement(_ identifier: String) -> String {
    "identifier \"\(identifier)\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"\(team)\""
}
let appRequirement = requirement(staging), helperRequirement = requirement(helperName)
func signCommand(_ target: URL, identifier: String, requirement: String) -> [String] {
    ["/usr/bin/codesign", "--force", "--sign", signer ?? "", "--timestamp=none",
     "--identifier", identifier, "--requirements", "=designated => " + requirement, target.path]
}
let plan = [signCommand(helper, identifier: helperName, requirement: helperRequirement),
            signCommand(app, identifier: staging, requirement: appRequirement),
            ["/usr/bin/codesign", "--verify", "--deep", "--strict", app.path]]

// Only a real Staging bundle: never Working, Preview, Dev or the private remote-test app,
// which have their own identities.
func refuseUnlessStaging() {
    let files = FileManager.default
    guard let kind = try? files.attributesOfItem(atPath: app.path)[.type] as? FileAttributeType, kind == .typeDirectory else {
        fail("\(app.path) is not an app folder (a link is refused). Nothing signed.")
    }
    guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
          let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
        fail("Cannot read the app's Info.plist. Nothing signed.")
    }
    guard info["CFBundleIdentifier"] as? String == staging,
          betaEdition ? (info["SilkwireEdition"] as? String == "beta" && info["SilkwireEnvironment"] == nil) : info["SilkwireEnvironment"] as? String == "staging",
          info["CFBundleExecutable"] as? String == "Silkwire", info["SilkwireRemoteTestLibrary"] == nil else {
        fail("This is not a Silkwire \(betaEdition ? "Beta" : "Staging") build (bundle ID \(info["CFBundleIdentifier"] as? String ?? "none")). Nothing signed.")
    }
    for piece in [executable, helper] {
        guard (try? files.attributesOfItem(atPath: piece.path)[.type] as? FileAttributeType) == .typeRegular else {
            fail("Missing or linked \(piece.lastPathComponent) in the app. Nothing signed.")
        }
    }
}

@discardableResult
func run(_ command: [String], quiet: Bool = false) -> (status: Int32, output: String) {
    let job = Process(), pipe = Pipe()
    job.executableURL = URL(fileURLWithPath: command[0]); job.arguments = Array(command.dropFirst())
    job.standardOutput = pipe; job.standardError = pipe
    do { try job.run() } catch { fail("Could not run \(command[0]): \(error.localizedDescription)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); job.waitUntilExit()
    let output = String(decoding: data, as: UTF8.self)
    if !quiet && !output.isEmpty { print(output, terminator: output.hasSuffix("\n") ? "" : "\n") }
    return (job.terminationStatus, output)
}

/// Ask the kernel, as build.swift does; an inherited flag proves nothing.
func sandboxed() -> Bool {
    guard let library = dlopen("/usr/lib/system/libsystem_sandbox.dylib", RTLD_LAZY) else { return false }
    defer { dlclose(library) }
    guard let symbol = dlsym(library, "sandbox_check") else { return false }
    let check = unsafeBitCast(symbol, to: (@convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32).self)
    return check(getpid(), nil, 0) == 1
}

/// codesign prints a requirement in its own canonical text (quotes only where it needs them);
/// csreq compiles ours and prints it the same way, without signing or reading anything.
func canonical(_ requirement: String) -> String? {
    let result = run(["/usr/bin/csreq", "-r=designated => " + requirement, "-t"], quiet: true)
    let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    return result.status == 0 && text.hasPrefix("designated => ") ? text : nil
}

/// Read-only. True only when both pieces carry exactly the Developer ID requirement for this
/// Team ID, are signed by a Developer ID Application certificate of that team (not ad-hoc), and
/// actually satisfy the requirement (an ad-hoc binary can carry a requirement it does not meet).
func signedWithIdentity() -> [String] {
    var problems: [String] = []
    for (piece, identifier, requirement) in [(helper, helperName, helperRequirement), (app, staging, appRequirement)] {
        let name = piece.lastPathComponent
        let shown = run(["/usr/bin/codesign", "-d", "-r-", piece.path], quiet: true)
        let line = shown.output.split(separator: "\n").map(String.init).first { $0.contains("designated =>") } ?? "(none)"
        guard let expected = canonical(requirement) else { problems.append("\(name): csreq could not compile the Developer ID requirement"); continue }
        if line != expected { problems.append("\(name): requirement is \(line)") }
        let details = run(["/usr/bin/codesign", "-d", "--verbose=2", piece.path], quiet: true).output.split(separator: "\n").map(String.init)
        if details.contains("Signature=adhoc") { problems.append("\(name): ad-hoc signature") }
        if !details.contains("Identifier=" + identifier) { problems.append("\(name): identifier is not \(identifier)") }
        let shownTeam = details.first { $0.hasPrefix("TeamIdentifier=") } ?? "TeamIdentifier=(none)"
        if shownTeam != "TeamIdentifier=" + team { problems.append("\(name): \(shownTeam), not \(team)") }
        let signedBy = details.first { $0.hasPrefix("Authority=") } ?? "Authority=(none)"
        if !(signedBy.hasPrefix("Authority=Developer ID Application: ") && signedBy.hasSuffix("(" + team + ")")) { problems.append("\(name): signed by \(signedBy), not a Developer ID Application certificate of \(team)") }
        let meets = run(["/usr/bin/codesign", "--verify", "--strict", "-R", "=" + requirement, piece.path], quiet: true)
        if meets.status != 0 { problems.append("\(name): does not satisfy the Developer ID requirement for \(team)") }
    }
    if run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app.path], quiet: true).status != 0 { problems.append("bundle: codesign --verify --deep --strict failed") }
    return problems
}

/// SHA-256 of every file except the code signature, and of the two executables with their
/// signatures removed. Re-signing may change only signatures.
func payload() -> [String: String] {
    let files = FileManager.default
    var result: [String: String] = [:]
    let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("sign-staging-" + UUID().uuidString)
    try? files.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: scratch) }
    guard let walk = files.enumerator(at: app, includingPropertiesForKeys: [.isRegularFileKey]) else { fail("Cannot read the app. Nothing signed.") }
    for case let file as URL in walk where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
        let key = String(file.standardizedFileURL.path.dropFirst(app.path.count + 1))
        if key.hasPrefix("Contents/_CodeSignature/") { continue }
        var data = (try? Data(contentsOf: file)) ?? Data()
        if key == "Contents/MacOS/Silkwire" || key == "Contents/Helpers/" + helperName {
            let copy = scratch.appendingPathComponent(UUID().uuidString)
            try? data.write(to: copy)
            guard run(["/usr/bin/codesign", "--remove-signature", copy.path], quiet: true).status == 0 else { fail("Cannot compare \(key) without its signature.") }
            data = (try? Data(contentsOf: copy)) ?? Data()
        }
        result[key] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    return result
}

refuseUnlessStaging()
if planOnly {
    print("Plan for \(app.path)")
    print("Signing certificate: \(signer ?? ""), Team ID \(team). No certificate hash goes into either requirement.")
    print("Requirement the app will carry:    designated => " + appRequirement)
    print("Requirement the helper will carry: designated => " + helperRequirement)
    for command in plan { print(command.map { $0.contains(" ") || $0.contains("\"") ? "'" + $0 + "'" : $0 }.joined(separator: " ")) }
    print("Nothing signed; no Keychain item read.")
    exit(0)
}
if checkOnly {
    let problems = signedWithIdentity()
    if problems.isEmpty { print("Signed with Developer ID for team \(team): \(app.path)"); exit(0) }
    fail("Not signed with Developer ID for team \(team):\n  " + problems.joined(separator: "\n  "), 2)
}
guard !sandboxed() else {
    fail("Signing with Developer ID needs Jason's login keychain, so it never runs in a sandbox. Nothing signed.", 77)
}
let before = payload()
// Inner code first, then the bundle that seals it.
for command in plan.prefix(2) {
    guard run(command).status == 0 else { fail("codesign failed; the app is left unverified and must not be installed. Rebuild or re-copy it.") }
}
let after = payload()
guard before == after else {
    let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
    fail("Signing changed more than signatures: \(changed.joined(separator: ", ")). Do not install this app.")
}
let problems = signedWithIdentity()
guard problems.isEmpty else { fail("Signed, but the check failed:\n  " + problems.joined(separator: "\n  ") + "\nDo not install this app.", 2) }
print("Signed with \(signer ?? "") for team \(team); payload unchanged (\(after.count) files).")
print("designated => " + appRequirement)
