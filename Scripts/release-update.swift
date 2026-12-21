#!/usr/bin/env swift
import CryptoKit
import Darwin
import Foundation

private struct ReleaseError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private let files = FileManager.default
// The public feed and disposable loopback rehearsals both carry Beta only.
private let appName = (ProcessInfo.processInfo.environment["SILKWIRE_BETA_APP_NAME"] ?? "Silkwire Beta") + ".app"
private let betaID = "app.silkwire.mac"
private let helperName = "silkwire-update-helper"
private let feedAddress = "https://silkwire.si/updates/appcast.xml"
private let sparkleNamespace = "http://www.andymatuschak.org/xml-namespaces/sparkle"
private let testEntitlement = "com.apple.security.cs.disable-library-validation"
private let codesign = "/usr/bin/codesign"

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw ReleaseError(message) }
}

private func run(_ tool: String, _ args: [String], capture: Bool = false, home: URL? = nil) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = args
    if let home {
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["HOME": home.path, "CFFIXED_USER_HOME": home.path], uniquingKeysWith: { _, value in value })
    }
    let pipe = Pipe()
    if capture {
        process.standardOutput = pipe
        process.standardError = pipe
    }
    try process.run()
    let output = capture ? String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) : ""
    process.waitUntilExit()
    try require(process.terminationStatus == 0,
                "\(tool) failed (\(process.terminationStatus))" + (output.isEmpty ? "" : "\n" + output))
    return output.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func matches(_ value: String, _ pattern: String) -> Bool {
    value.range(of: pattern, options: .regularExpression) != nil
}

private func buildNumber(_ text: String?) throws -> Int {
    guard let text, matches(text, #"\A[1-9][0-9]{0,8}\z"#), let number = Int(text) else {
        throw ReleaseError("Expected a build number from 1 to 999999999.")
    }
    return number
}

private func canonicalPath(_ url: URL) throws -> String {
    guard let path = realpath(url.path, nil) else {
        throw ReleaseError("Cannot resolve \(url.path).")
    }
    defer { free(path) }
    return String(cString: path)
}

private func direct(_ path: URL, _ kind: FileAttributeType) throws {
    let actual = try files.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType
    try require(actual == kind && path.resolvingSymlinksInPath().path == path.path,
                "Missing, linked, or wrong file type: \(path.path)")
}

private func plist(_ path: URL) throws -> [String: Any] {
    let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: path), format: nil)
    guard let info = value as? [String: Any] else { throw ReleaseError("Invalid plist: \(path.path)") }
    return info
}

private struct App {
    let path: URL
    let identifier: String
    let build: Int
    let channel: String
    let publicKey: Curve25519.Signing.PublicKey
    let feed: URL
    let rehearsal: Bool

    let assetURL: URL?

    init(_ path: URL, rehearsal: Bool, asset: String? = nil) throws {
        try direct(path, .typeDirectory)
        let infoPath = path.appendingPathComponent("Contents/Info.plist")
        try direct(infoPath, .typeRegular)
        let info = try plist(infoPath)
        self.path = path
        self.rehearsal = rehearsal
        identifier = rehearsal ? betaID + ".updater-test" : betaID
        try require(path.lastPathComponent == appName && info["CFBundleIdentifier"] as? String == identifier
                    && info["SilkwireEdition"] as? String == "beta"
                    && info["SilkwireRemoteTestLibrary"] == nil && info["CFBundleExecutable"] as? String == "Silkwire",
                    "Expected a \(rehearsal ? "disposable updater-test" : "release") \(appName) (bundle ID \(identifier), edition beta).")
        try checkBetaContents(path, info: info, rehearsal: rehearsal)
        build = try buildNumber(info["CFBundleVersion"] as? String)
        if let asset {
            try require(!rehearsal, "A rehearsal uses its loopback feed only.")
            assetURL = try githubAsset(asset, build: build)
        } else { assetURL = nil }
        guard let rawKey = (info["SUPublicEDKey"] as? String).flatMap({ Data(base64Encoded: $0) }),
              rawKey.count == 32, let url = (info["SUFeedURL"] as? String).flatMap({ URL(string: $0) }),
              let format = info["SilkwireLibraryFormat"] as? String,
              matches(format, #"\Asqlite-[0-9]+-workspace-[0-9]+\z"#) else {
            throw ReleaseError("Missing or invalid Sparkle public key, feed address, or library format.")
        }
        publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: rawKey)
        channel = "mac-" + format
        feed = url
        let localFeed = url.scheme == "http" && url.host == "127.0.0.1" && url.port != nil
            && url.path == "/appcast.xml" && url.user == nil && url.password == nil
            && url.query == nil && url.fragment == nil
        try require(rehearsal ? localFeed : url.absoluteString == feedAddress, "Unexpected feed address: \(url)")
        try require(info["SURequireSignedFeed"] as? Bool == true && info["SUVerifyUpdateBeforeExtraction"] as? Bool == true,
                    "Signed feeds and verification before extraction must both be enabled.")
    }

    var zipName: String { "Silkwire-\(build).zip" }
    var zipURL: URL { assetURL ?? feed.deletingLastPathComponent().appendingPathComponent(zipName) }

    func checkBuild(after previous: Int) throws {
        try require(build > previous, "Build \(build) must be greater than \(previous).")
        print("PASS build \(build) > \(previous), feed \(feed), embedded Ed25519 public key")
    }
}

/// The Beta checker (plan §5). It refuses, naming what it found:
/// - the Staging name or ID anywhere in Info.plist (keys or values);
/// - a bundled source copy (Contents/Resources/Source) or source archive;
/// - a missing LICENSE or NOTICE in Contents/Resources;
/// - test or agent-test keys in Info.plist (a disposable rehearsal may carry only its own
///   updater-test identifier and its loopback feed);
/// - an absolute path into a person's home folder (/Users/<name>/) in any resource file.
private func checkBetaContents(_ app: URL, info: [String: Any], rehearsal: Bool) throws {
    var problems: [String] = []
    let plistText = String(decoding: try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0), as: UTF8.self)
    if plistText.range(of: "staging", options: .caseInsensitive) != nil { problems.append("Info.plist names Staging") }
    let testKeys = info.keys.filter { key in
        ["AgentTest", "RemoteTest", "UpdateBlockerCheck", "SilkwireEnvironment", "TestHarness", "Verification"].contains { key.localizedCaseInsensitiveContains($0) }
    }
    if !testKeys.isEmpty { problems.append("Info.plist has test keys: " + testKeys.sorted().joined(separator: ", ")) }
    if !rehearsal, info["NSHumanReadableCopyright"] as? String == "Disposable Silkwire updater rehearsal" || (info["CFBundleIdentifier"] as? String ?? "").hasSuffix(".updater-test") {
        problems.append("Info.plist is a disposable rehearsal build")
    }
    let resources = app.appendingPathComponent("Contents/Resources")
    for name in ["LICENSE", "NOTICE"] where !files.fileExists(atPath: resources.appendingPathComponent(name).path) {
        problems.append("Contents/Resources/\(name) is missing")
    }
    // Compare resolved paths: a release folder reached through a symlink (/var is /private/var)
    // must not make every path inside the app look like something else.
    let root = app.resolvingSymlinksInPath().standardizedFileURL.path
    if let walk = files.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isRegularFileKey]) {
        for case let url as URL in walk {
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard path.hasPrefix(root + "/") else { continue }
            let relative = String(path.dropFirst(root.count + 1))
            let lower = url.lastPathComponent.lowercased()
            if relative == "Contents/Resources/Source" || lower.hasSuffix(".tar.gz") && lower.contains("source") || lower == "source.zip" {
                problems.append("bundled source copy: \(relative)")
            }
            guard relative.hasPrefix("Contents/Resources/"), (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let bytes = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { continue }
            let text = String(decoding: bytes, as: UTF8.self)
            if let range = text.range(of: #"/Users/(?!Shared/)[A-Za-z0-9._-]+/"#, options: .regularExpression) {
                problems.append("home folder path \(text[range]) in \(relative)")
            }
        }
    }
    try require(problems.isEmpty, "Refused Silkwire Beta bundle: " + problems.joined(separator: "; ") + ".")
    print("PASS Beta contents: no Staging name or ID, no source copy, LICENSE and NOTICE, no test keys, no home-folder paths in resources")
}

/// What a real release must carry (Beta 15 preparation). The build number and the public key are
/// given per release, never written into this script: `--expected-build N` and `--public-key-file
/// PATH`, a file holding only the release's base64 Ed25519 public key (never the private key, never
/// a Keychain lookup). The feed is the one fixed address. Rehearsals don't use this: their feed is
/// loopback and their key is throwaway.
private struct ReleaseFields {
    let build: Int
    let publicKey: Data
    let keyFile: URL

    init(build: String, keyFile: URL) throws {
        self.build = try buildNumber(build)
        try require(files.fileExists(atPath: keyFile.path), "The public key file is missing: \(keyFile.path). Export the release public key to a file first; nothing reads Keychain here.")
        try direct(keyFile, .typeRegular)
        let text = try String(contentsOf: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard matches(text, #"\A[A-Za-z0-9+/]{43}=\z"#), let raw = Data(base64Encoded: text), raw.count == 32,
              (try? Curve25519.Signing.PublicKey(rawRepresentation: raw)) != nil else {
            throw ReleaseError("The public key file must hold only the release's base64 Ed25519 public key (32 bytes): \(keyFile.path)")
        }
        publicKey = raw
        self.keyFile = keyFile
    }
}

private func fingerprint(_ key: Data) -> String {
    SHA256.hash(data: key).prefix(8).map { String(format: "%02x", $0) }.joined()
}

/// Refuses an app that is missing, or has the wrong, Sparkle framework, public update key, feed
/// address or build number. It reads Info.plist itself so each field is named on its own, and it
/// lists every problem at once. It doesn't depend on signatures, so it runs before signing, on the
/// signed copy, and on the app inside the final ZIP.
private func checkReleaseFields(_ app: URL, _ expected: ReleaseFields) throws {
    var problems: [String] = []
    let info = (try? plist(app.appendingPathComponent("Contents/Info.plist"))) ?? [:]
    if info.isEmpty { problems.append("Contents/Info.plist is missing or unreadable") }

    // Sparkle: the pinned 2.10.1 framework inside the app, and the app's executable loading it.
    let framework = app.appendingPathComponent("Contents/Frameworks/Sparkle.framework")
    var isFolder: ObjCBool = false
    if !files.fileExists(atPath: framework.path, isDirectory: &isFolder) || !isFolder.boolValue
        || framework.resolvingSymlinksInPath().path != framework.path {
        problems.append("Sparkle: Contents/Frameworks/Sparkle.framework is missing")
    } else {
        let current = try? files.destinationOfSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path)
        let sparkleInfo = try? plist(framework.appendingPathComponent("Versions/B/Resources/Info.plist"))
        let version = sparkleInfo?["CFBundleShortVersionString"] as? String
        if current != "B" { problems.append("Sparkle: Versions/Current is \(current ?? "missing"), expected B") }
        if sparkleInfo?["CFBundleIdentifier"] as? String != "org.sparkle-project.Sparkle" || version != "2.10.1" {
            problems.append("Sparkle: framework is \(version ?? "missing"), expected the pinned 2.10.1")
        }
        if !files.isReadableFile(atPath: framework.appendingPathComponent("Versions/B/Sparkle").path) {
            problems.append("Sparkle: Versions/B/Sparkle is missing")
        }
    }
    let executable = app.appendingPathComponent("Contents/MacOS/Silkwire")
    if let loads = try? run("/usr/bin/otool", ["-L", executable.path], capture: true),
       let commands = try? run("/usr/bin/otool", ["-l", executable.path], capture: true) {
        if !loads.contains("@rpath/Sparkle.framework/Versions/B/Sparkle ") {
            problems.append("Sparkle: Contents/MacOS/Silkwire doesn't load Sparkle (built without --sparkle-sdk)")
        }
        if !commands.contains("path @executable_path/../Frameworks ") {
            problems.append("Sparkle: Contents/MacOS/Silkwire has no @executable_path/../Frameworks search path")
        }
    } else {
        problems.append("Sparkle: Contents/MacOS/Silkwire is missing or not an executable")
    }

    // Every program inside opens on the oldest macOS the app says it supports. The update helper once
    // needed the build Mac's macOS, so updates stopped on every older Mac (builds 18 and 19).
    let oldest = info["LSMinimumSystemVersion"] as? String
    if oldest == nil { problems.append("Oldest macOS: LSMinimumSystemVersion is missing") }
    let contents = app.appendingPathComponent("Contents")
    let magics: Set<Data> = [Data([0xCF, 0xFA, 0xED, 0xFE]), Data([0xCE, 0xFA, 0xED, 0xFE]), Data([0xCA, 0xFE, 0xBA, 0xBE]), Data([0xCA, 0xFE, 0xBA, 0xBF])]
    for case let file as URL in files.enumerator(at: contents, includingPropertiesForKeys: [.isRegularFileKey]) ?? .init() {
        guard let oldest, (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let handle = try? FileHandle(forReadingFrom: file) else { continue }
        let magic = (try? handle.read(upToCount: 4)) ?? Data(); try? handle.close()
        guard magics.contains(magic) else { continue }
        let name = file.path.range(of: ".app/").map { String(file.path[$0.upperBound...]) } ?? file.lastPathComponent
        guard let commands = try? run("/usr/bin/otool", ["-arch", "all", "-l", file.path], capture: true) else {
            problems.append("Oldest macOS: \(name) couldn't be read"); continue
        }
        let needs = commands.split(separator: "\n").compactMap { line -> String? in
            let words = line.split(separator: " ")
            return words.count == 2 && words[0] == "minos" ? String(words[1]) : nil
        }
        for need in Set(needs) where need.compare(oldest, options: .numeric) == .orderedDescending {
            problems.append("Oldest macOS: \(name) needs macOS \(need), but the app says \(oldest)")
        }
    }

    // Public update key: exactly the release key in the key file.
    let keyText = info["SUPublicEDKey"] as? String
    let key = keyText.flatMap { Data(base64Encoded: $0) }
    if keyText == nil {
        problems.append("Public update key: SUPublicEDKey is missing")
    } else if key?.count != 32 {
        problems.append("Public update key: SUPublicEDKey isn't a base64 Ed25519 public key")
    } else if key != expected.publicKey {
        problems.append("Public update key: SUPublicEDKey (fingerprint \(fingerprint(key!))) isn't the release key in \(expected.keyFile.path) (fingerprint \(fingerprint(expected.publicKey)))")
    }

    // Feed: the one published address.
    switch info["SUFeedURL"] as? String {
    case nil: problems.append("Feed: SUFeedURL is missing")
    case let feed? where feed != feedAddress: problems.append("Feed: SUFeedURL is \(feed), expected \(feedAddress)")
    default: break
    }

    // Build number: exactly the one this release was given.
    switch info["CFBundleVersion"] as? String {
    case nil: problems.append("Build: CFBundleVersion is missing")
    case let build? where build != String(expected.build): problems.append("Build: CFBundleVersion is \(build), expected \(expected.build)")
    default: break
    }

    try require(problems.isEmpty, "Refused release fields in \(app.lastPathComponent): " + problems.joined(separator: "; ") + ".")
    print("PASS release fields in \(app.lastPathComponent): Sparkle 2.10.1 framework loaded by the app, public key \(fingerprint(expected.publicKey)), feed \(feedAddress), build \(expected.build)")
}

private struct CodePart {
    let target: URL
    let binary: URL
    let identifier: String
    let frameworkVersion: String?
}

private func signingOrder(_ app: App) throws -> [CodePart] {
    let framework = "Contents/Frameworks/Sparkle.framework"
    let version = framework + "/Versions/B"
    let info = try plist(app.path.appendingPathComponent(version + "/Resources/Info.plist"))
    let actualVersion = try files.destinationOfSymbolicLink(
        atPath: app.path.appendingPathComponent(framework + "/Versions/Current").path)
    try require(info["CFBundleShortVersionString"] as? String == "2.10.1" && actualVersion == "B",
                "Expected the pinned Sparkle 2.10.1 framework layout.")

    // SDK frameworks have aliases into Versions/B. Sign the real version and its nested code.
    let entries: [(String, String, String, String?)] = [
        (version + "/Autoupdate", "", "org.sparkle-project.Sparkle.Autoupdate", nil),
        (version + "/Updater.app", "/Contents/MacOS/Updater", "org.sparkle-project.Sparkle.Updater", nil),
        (version + "/XPCServices/Downloader.xpc", "/Contents/MacOS/Downloader", "org.sparkle-project.DownloaderService", nil),
        (version + "/XPCServices/Installer.xpc", "/Contents/MacOS/Installer", "org.sparkle-project.InstallerLauncher", nil),
        (framework, "/Versions/B/Sparkle", "org.sparkle-project.Sparkle", "B"),
        ("Contents/Helpers/" + helperName, "", helperName, nil),
        ("", "Contents/MacOS/Silkwire", app.identifier, nil)
    ]
    let parts = try entries.map { path, executable, id, frameworkVersion in
        let target = path.isEmpty ? app.path : app.path.appendingPathComponent(path)
        let binary = app.path.appendingPathComponent(path + executable)
        try direct(target, executable.isEmpty ? .typeRegular : .typeDirectory)
        try direct(binary, .typeRegular)
        return CodePart(target: target, binary: binary, identifier: id, frameworkVersion: frameworkVersion)
    }

    // Fail closed if the bundle ever adds another code object or a link outside itself.
    let machO: Set<UInt32> = [0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe, 0xcafebabe, 0xbebafeca, 0xcafebabf, 0xbfbafeca]
    let base = try canonicalPath(app.path) + "/"
    let expected = try Set(parts.map { try canonicalPath($0.binary) })
    var found = Set<String>()
    var walkError: Error?
    guard let walk = files.enumerator(at: app.path, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey],
                                      errorHandler: { _, error in walkError = error; return false }) else {
        throw ReleaseError("Cannot inventory \(app.path).")
    }
    for case let path as URL in walk {
        let attributes = try path.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        if attributes.isSymbolicLink == true {
            let resolved = try canonicalPath(path)
            try require(resolved.hasPrefix(base),
                        "Bundle symlink escapes the app: \(path.path)")
        } else if attributes.isRegularFile == true {
            let handle = try FileHandle(forReadingFrom: path)
            defer { try? handle.close() }
            let prefix = try handle.read(upToCount: 4) ?? Data()
            let magic = prefix.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            if machO.contains(magic) { found.insert(try canonicalPath(path)) }
        }
    }
    if let walkError { throw walkError }
    try require(found == expected, "Unexpected Mach-O inventory. Missing: \(expected.subtracting(found).sorted()). Extra: \(found.subtracting(expected).sorted()).")
    return parts
}

private func requirement(_ identifier: String, _ team: String) -> String {
    // Same Developer ID requirement as sign-staging.swift, including for the installer helper.
    """
    identifier "\(identifier)" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "\(team)"
    """
}

private func sign(_ app: App, identity: String, team: String?, scratch: URL) throws {
    let entitlements = scratch.appendingPathComponent("rehearsal-entitlements.plist")
    if app.rehearsal {
        let data = try PropertyListSerialization.data(fromPropertyList: [testEntitlement: true], format: .xml, options: 0)
        try data.write(to: entitlements)
    }
    for part in try signingOrder(app) {
        print("Signing \(part.target.lastPathComponent)")
        // All pinned SDK parts and Silkwire use standard APIs and separate provider
        // processes. No entitlement overrides, including library-validation exceptions.
        var args = ["--force", "--sign", identity, team == nil ? "--timestamp=none" : "--timestamp",
                    "--options", "runtime", "--identifier", part.identifier]
        if let team { args += ["--requirements", "=designated => " + requirement(part.identifier, team)] }
        // With ad-hoc signatures dyld cannot match the test app's team to Sparkle.
        if app.rehearsal && part.target == app.path { args += ["--entitlements", entitlements.path] }
        if let version = part.frameworkVersion { args += ["--bundle-version", version] }
        _ = try run(codesign, args + [part.target.path])
    }
}

private func verifyCode(_ app: App, team: String?, ticket: Bool) throws -> [String] {
    var hashes: [String] = []
    for part in try signingOrder(app) {
        let target = part.target.path
        let label = part.target.lastPathComponent
        let archs = try run("/usr/bin/lipo", ["-archs", part.binary.path], capture: true).split(separator: " ")
        var args = ["--verify", "--strict", "--all-architectures"]
        if let team { args += ["-R", "=" + requirement(part.identifier, team)] }
        _ = try run(codesign, args + [target], capture: true)
        for arch in archs {
            let output = try run(codesign, ["-d", "--arch", String(arch), "--verbose=4", target], capture: true)
            let lines = output.components(separatedBy: .newlines)
            try require(lines.contains("Identifier=" + part.identifier), "\(label) \(arch): wrong signing identifier.")
            let flags = lines.first { $0.hasPrefix("CodeDirectory ") } ?? ""
            try require(matches(flags, #"flags=0x[0-9a-f]+\([^)]*\bruntime\b"#), "\(label) \(arch): missing hardened runtime.")
            if let team {
                try require(lines.contains("TeamIdentifier=" + team), "\(label) \(arch): wrong signing team.")
                try require(lines.contains { $0.hasPrefix("Timestamp=") }, "\(label) \(arch): missing secure timestamp.")
                let displayed = try run(codesign, ["-d", "--arch", String(arch), "-r-", target], capture: true)
                let expected = try run("/usr/bin/csreq", ["-r=designated => " + requirement(part.identifier, team), "-t"], capture: true)
                try require(displayed.components(separatedBy: .newlines).contains(expected),
                            "\(label) \(arch): designated requirement changed.")
            } else {
                try require(lines.contains("Signature=adhoc"), "\(label) \(arch): expected an ad-hoc signature.")
            }
            let entitlements = try run(codesign, ["-d", "--arch", String(arch), "--entitlements", "-", "--xml", target], capture: true)
            var actual: [String: Any] = [:]
            if let xml = entitlements.range(of: "<?xml"),
               let end = entitlements.range(of: "</plist>"), xml.lowerBound < end.upperBound {
                let parsed = try PropertyListSerialization.propertyList(
                    from: Data(entitlements[xml.lowerBound..<end.upperBound].utf8), format: nil)
                guard let values = parsed as? [String: Any] else { throw ReleaseError("\(label): malformed entitlements.") }
                actual = values
            }
            let testHost = app.rehearsal && part.target == app.path
            try require(testHost ? actual.count == 1 && actual[testEntitlement] as? Bool == true : actual.isEmpty,
                        "\(label) \(arch): unexpected entitlements.")
            guard let hash = lines.first(where: { $0.hasPrefix("CDHash=") }) else {
                throw ReleaseError("\(label) \(arch): missing code directory hash.")
            }
            hashes.append("\(label) \(arch) \(hash)")
        }
        print("PASS \(label) [\(archs.joined(separator: " "))] signature and hardened runtime"
              + (team == nil ? "" : ", team, secure timestamp and designated requirement"))
    }
    _ = try run(codesign, ["--verify", "--deep", "--strict", "--all-architectures", app.path.path], capture: true)
    if ticket {
        _ = try run("/usr/bin/xcrun", ["stapler", "validate", app.path.path], capture: true)
        print("PASS stapled ticket")
        _ = try run("/usr/bin/syspolicy_check", ["distribution", app.path.path])
        print("PASS Gatekeeper distribution assessment")
    }
    return hashes
}

private struct FeedItem {
    let build: Int
    let channel: String?
    let enclosure: XMLElement
}

private func feedItems(_ path: URL, app: App) throws -> [FeedItem] {
    try direct(path, .typeRegular)
    let data = try Data(contentsOf: path)
    let marker = Data("<!-- sparkle-signatures:\n".utf8)
    guard let footer = data.range(of: marker, options: .backwards),
          let tail = String(data: data[footer.upperBound...], encoding: .utf8) else {
        throw ReleaseError("Missing Sparkle appcast signature footer.")
    }
    let fields = tail.components(separatedBy: "\n")
    let prefix = data[..<footer.lowerBound]
    guard fields.count >= 3, fields[0].hasPrefix("edSignature: "), fields[1].hasPrefix("length: "),
          fields.dropFirst(2).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) == "-->",
          let signature = Data(base64Encoded: String(fields[0].dropFirst("edSignature: ".count))),
          Int(fields[1].dropFirst("length: ".count)) == prefix.count,
          app.publicKey.isValidSignature(signature, for: prefix) else {
        throw ReleaseError("Appcast length or Ed25519 signature failed with the app's embedded public key.")
    }
    print("PASS appcast signature with the embedded public key")
    let document = try XMLDocument(data: prefix, options: [.nodeLoadExternalEntitiesNever])
    try require(document.dtd == nil, "Unexpected appcast DTD.")
    try require(!document.xmlString.localizedCaseInsensitiveContains("staging"), "Staging metadata in Beta appcast.")
    let items = try document.nodes(forXPath: "/rss/channel/item")
    let channels = try document.nodes(forXPath: "/rss/channel")
    let enclosures = try document.nodes(forXPath: "//*[local-name()='enclosure']")
    try require(channels.count == 1 && enclosures.count == items.count, "Unexpected channel or additional enclosure.")
    try require(!items.isEmpty, "No appcast items.")
    return try items.map { node in
        guard let item = node as? XMLElement, item.elements(forName: "enclosure").count == 1,
              let enclosure = item.elements(forName: "enclosure").first,
              enclosure.attribute(forLocalName: "deltaFrom", uri: sparkleNamespace) == nil else {
            throw ReleaseError("Expected one full ZIP enclosure per appcast item.")
        }
        let itemVersion = item.elements(forLocalName: "version", uri: sparkleNamespace)
        try require(itemVersion.count == 1 && enclosure.attribute(forLocalName: "version", uri: sparkleNamespace) == nil,
                    "Missing or ambiguous appcast build number.")
        let labels = item.elements(forLocalName: "channel", uri: sparkleNamespace)
        try require(labels.count == 1 && labels.first?.stringValue?.hasPrefix("mac-") == true,
                    "Expected exactly one Beta channel.")
        return FeedItem(build: try buildNumber(itemVersion.first?.stringValue),
                        channel: labels.first?.stringValue,
                        enclosure: enclosure)
    }
}

private func checkArchive(_ zip: URL, feed: URL, app: App) throws {
    let items = try feedItems(feed, app: app)
    try require(items.count == 1 && items[0].build == app.build && items[0].channel == app.channel,
                "Appcast doesn't offer exactly build \(app.build) on \(app.channel); found \(items.map(\.build)).")
    let enclosure = items[0].enclosure
    try require(enclosure.attribute(forName: "url")?.stringValue == app.zipURL.absoluteString,
                "Appcast doesn't point to \(app.zipURL).")
    try direct(zip, .typeRegular)
    let bytes = try Data(contentsOf: zip, options: [.mappedIfSafe])
    try require(enclosure.attribute(forName: "length")?.stringValue == String(bytes.count),
                "Appcast enclosure length differs from the exact ZIP.")
    guard let value = enclosure.attribute(forLocalName: "edSignature", uri: sparkleNamespace)?.stringValue,
          let signature = Data(base64Encoded: value), app.publicKey.isValidSignature(signature, for: bytes) else {
        throw ReleaseError("ZIP Ed25519 signature failed with the app's embedded public key.")
    }
    print("PASS enclosure URL, \(bytes.count) bytes and ZIP signature")
}

private func scratch<T>(in parent: URL, _ work: (URL) throws -> T) throws -> T {
    let dir = parent.appendingPathComponent(".release-\(UUID().uuidString)", isDirectory: true)
    try files.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { if files.fileExists(atPath: dir.path) { try? files.removeItem(at: dir) } }
    return try work(dir)
}

// Pin the initial enclosure to the named build, not a moving latest/download URL.
// generate_appcast receives the prefix before it signs the feed.
private func githubAsset(_ text: String, build: Int) throws -> URL {
    let pattern = #"\Ahttps://github\.com/[A-Za-z0-9-]+/[A-Za-z0-9_-][A-Za-z0-9._-]*/releases/download/([A-Za-z0-9][A-Za-z0-9._+-]*)/Silkwire-"# + String(build) + #"\.zip\z"#
    guard matches(text, pattern), let url = URL(string: text), url.absoluteString == text,
          url.deletingLastPathComponent().lastPathComponent.contains(where: { $0.isNumber }) else {
        throw ReleaseError("Expected a versioned GitHub Releases URL ending in /Silkwire-\(build).zip.")
    }
    return url
}

private func githubRedirect(_ text: String) throws -> URL {
    // Validate the raw authority as well as the parsed URL. Never pass an unchecked
    // Location, credentials, port or alternate spelling of the host back to curl.
    let hosts = ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
    guard let url = URL(string: text), let host = url.host, hosts.contains(host),
          text.hasPrefix("https://" + host + "/"), !text.contains("\\"),
          url.absoluteString == text, url.fragment == nil, url.user == nil, url.password == nil, url.port == nil else {
        throw ReleaseError("Refused an unexpected GitHub asset redirect.")
    }
    return url
}

private func download(_ url: URL, to destination: URL, limit: Int, allowMissing: Bool = false,
                      github: Bool = false) throws -> Bool {
    var current = url
    for hop in 0...5 {
        // Never use --location. curl resolves relative redirects but makes only one request.
        let response = try run("/usr/bin/curl", ["--disable", "--globoff", "--noproxy", "127.0.0.1", "--silent", "--show-error",
            "--connect-timeout", "15", "--max-time", "180", "--max-filesize", String(limit),
            "--proto", url.scheme == "https" ? "=https" : "=http", "--header", "Cache-Control: no-cache",
            "--output", destination.path, "--write-out", "%{http_code}\\n%{redirect_url}", current.absoluteString], capture: true)
        let fields = response.components(separatedBy: "\n")
        if fields == ["404"] && allowMissing { return false }
        if fields == ["200"] { return true }
        guard github, hop < 5, fields.count == 2, ["301","302","303","307","308"].contains(fields[0]) else {
            throw ReleaseError("Unexpected download response (HTTP \(fields[0])), missing target or too many redirects.")
        }
        current = try githubRedirect(fields[1])
    }
    throw ReleaseError("Too many redirects.")
}

private func digest(_ zip: URL) throws -> String {
    try SHA256.hash(data: Data(contentsOf: zip, options: [.mappedIfSafe])).map { String(format: "%02x", $0) }.joined()
}

private func verifyPackage(_ app: App, zip: URL, feed: URL, team: String?, live: Bool, fields: ReleaseFields? = nil) throws {
    let updates = zip.deletingLastPathComponent()
    try direct(updates, .typeDirectory)
    let names = try files.contentsOfDirectory(atPath: updates.path)
    try require(Set(names) == ["appcast.xml", app.zipName], "Expected just one Beta ZIP and appcast.xml in updates.")
    try direct(app.path.appendingPathComponent("Contents/Resources/Sparkle-LICENSE.txt"), .typeRegular)
    if let fields { try checkReleaseFields(app.path, fields) }
    // The prepare and local check commands validate notarization and Gatekeeper.
    // The live check proves the published ZIP is that exact checked artifact.
    let checkTicket = !app.rehearsal && !live
    let original = try verifyCode(app, team: team, ticket: checkTicket)
    try checkArchive(zip, feed: feed, app: app)
    try scratch(in: URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()) { dir in
        var archive = zip
        if live {
            let liveFeed = dir.appendingPathComponent("appcast.xml")
            archive = dir.appendingPathComponent(app.zipName)
            _ = try download(app.feed, to: liveFeed, limit: 2_000_000)
            // Authenticate and check the URL and build before making the enclosure request.
            try checkArchive(zip, feed: liveFeed, app: app)
            let localBytes = try Data(contentsOf: zip, options: [.mappedIfSafe])
            _ = try download(app.zipURL, to: archive, limit: localBytes.count, github: app.assetURL != nil)
            try checkArchive(archive, feed: liveFeed, app: app)
            let same = try Data(contentsOf: archive, options: [.mappedIfSafe]) == localBytes
            try require(same, "Downloaded ZIP differs byte-for-byte from the supplied final ZIP.")
        }
        let expanded = dir.appendingPathComponent("expanded")
        _ = try run("/usr/bin/ditto", ["-x", "-k", archive.path, expanded.path])
        if let fields { try checkReleaseFields(expanded.appendingPathComponent(appName), fields) }
        let bundled = try App(expanded.appendingPathComponent(appName), rehearsal: app.rehearsal)
        let names = try files.contentsOfDirectory(atPath: expanded.path)
        try require(names == [appName] && bundled.build == app.build
                    && bundled.publicKey.rawRepresentation == app.publicKey.rawRepresentation
                    && bundled.feed == app.feed, "ZIP doesn't contain exactly the expected app and build.")
        let archived = try verifyCode(bundled, team: team, ticket: checkTicket)
        try require(archived == original, "ZIP app signatures differ from the supplied finished app.")
        print("PASS \(live ? "downloaded" : "local") ZIP build \(app.build), SHA-256 \(try digest(archive))")
    }
    if app.rehearsal { print("REHEARSAL ONLY: Team ID, secure timestamp, notarization, stapled ticket and Gatekeeper require Developer ID.") }
}

private func zipApp(_ app: URL, to destination: URL) throws {
    _ = try run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", app.path, destination.path])
}

private func prepare(_ built: App, sdk: URL, root: URL, previous: Int, team: String?,
                     identity: String, notaryProfile: String?, first: Bool, testKey: URL?, fields: ReleaseFields?) throws {
    if let fields { try checkReleaseFields(built.path, fields) }
    try built.checkBuild(after: previous)
    let sdkInfo = try plist(sdk.appendingPathComponent("Sparkle.framework/Resources/Info.plist"))
    let appcastTool = sdk.appendingPathComponent("bin/generate_appcast")
    try require(sdkInfo["CFBundleShortVersionString"] as? String == "2.10.1"
                && files.isExecutableFile(atPath: appcastTool.path), "Expected the unpacked Sparkle 2.10.1 SDK.")
    try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try direct(root, .typeDirectory)
    let lock = open(root.appendingPathComponent(".release-lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    try require(lock >= 0, "Cannot open release lock.")
    defer { close(lock) }
    try require(flock(lock, LOCK_EX | LOCK_NB) == 0, "Another release is using \(root.path).")

    let existing = try files.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("build-") }
    let newestLocal = try existing.map { try buildNumber(String($0.dropFirst("build-".count))) }.max() ?? previous
    try require(built.build > newestLocal, "Build \(built.build) must be greater than local build \(newestLocal).")
    let final = root.appendingPathComponent("build-\(built.build)", isDirectory: true)
    try scratch(in: root) { staging in
        if !built.rehearsal {
            let currentFeed = staging.appendingPathComponent("current.xml")
            if try download(built.feed, to: currentFeed, limit: 2_000_000, allowMissing: first) {
                let newestPublished = try feedItems(currentFeed, app: built).map(\.build).max() ?? previous
                try require(built.build > newestPublished, "Build \(built.build) must be greater than published build \(newestPublished).")
            }
        }

        let finished = staging.appendingPathComponent("finished")
        let updates = finished.appendingPathComponent("updates")
        try files.createDirectory(at: updates, withIntermediateDirectories: true)
        let copy = finished.appendingPathComponent(appName)
        _ = try run("/usr/bin/ditto", ["--norsrc", built.path.path, copy.path])
        try files.copyItem(at: sdk.appendingPathComponent("LICENSE"),
                           to: copy.appendingPathComponent("Contents/Resources/Sparkle-LICENSE.txt"))
        let app = try App(copy, rehearsal: built.rehearsal, asset: built.assetURL?.absoluteString)
        try sign(app, identity: identity, team: team, scratch: staging)
        _ = try verifyCode(app, team: team, ticket: false)
        if let fields { try checkReleaseFields(app.path, fields) }

        if let notaryProfile {
            let submission = staging.appendingPathComponent("notary-submission.zip")
            try zipApp(copy, to: submission)
            let result = try run("/usr/bin/xcrun", ["notarytool", "submit", submission.path,
                                                     "--keychain-profile", notaryProfile, "--wait", "--output-format", "json"], capture: true)
            print(result)
            let reply = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
            try require(reply?["status"] as? String == "Accepted", "Apple did not accept the submission. Use the shown submission ID to get the notary log.")
            _ = try run("/usr/bin/xcrun", ["stapler", "staple", copy.path])
        }

        let zip = updates.appendingPathComponent(app.zipName)
        try zipApp(copy, to: zip)
        var generator = ["--channel", app.channel, "--maximum-deltas", "0",
                         "--download-url-prefix", String(app.zipURL.absoluteString.dropLast(app.zipName.count))]
        var home: URL?
        if let testKey {
            let cacheHome = staging.appendingPathComponent("tool-home")
            try files.createDirectory(at: cacheHome, withIntermediateDirectories: false)
            home = cacheHome
            generator += ["--ed-key-file", testKey.path]
        } else {
            generator += ["--account", "silkwire"]
        }
        _ = try run(appcastTool.path, generator + [updates.path], home: home)
        try verifyPackage(app, zip: zip, feed: updates.appendingPathComponent("appcast.xml"), team: team, live: false, fields: fields)
        try files.moveItem(at: finished, to: final)
        print("PASS release files: \(final.path)")
    }
}

private let usage = """
Usage:
  swift Scripts/release-update.swift verify-app --app PATH --expected-build N --public-key-file PATH
  swift Scripts/release-update.swift prepare --app PATH --sdk PATH --release-root PATH
      --previous-build N --expected-build N --public-key-file PATH
      --identity NAME_OR_SHA1 --team-id TEAM --notary-profile PROFILE [--asset-url URL] [--first-release]
  swift Scripts/release-update.swift check|check-live --release PATH --previous-build N
      --expected-build N --public-key-file PATH --team-id TEAM [--asset-url URL]
  swift Scripts/release-update.swift rehearse --app PATH --sdk PATH --release-root PATH
      --previous-build N --test-key PATH
  swift Scripts/release-update.swift check|check-live --release PATH --previous-build N --rehearsal

Only Silkwire Beta supports Sparkle (app.silkwire.mac,
"Silkwire Beta.app", channel mac-<library format>, ZIP Silkwire-N.zip). After a rename, set
SILKWIRE_BETA_APP_NAME to the new app name (bundle ID, library and channel stay the same).
Use the same release root every time. A first release can accept HTTP 404 from the configured feed.
Pass the identical --asset-url https://github.com/OWNER/REPO/releases/download/TAG/Silkwire-N.zip
to prepare, check and check-live for a GitHub release. The tag must include a version number.
Use check-live after prepare or check has approved the final local ZIP.
verify-app reads a built app before signing: the Sparkle 2.10.1 framework, the public key (equal to
the one in --public-key-file, a file with only the base64 public key), the feed and the build number.
prepare, check and check-live run the same check on every copy of the app. It needs no Keychain.
Rehearsal accepts only the disposable bundle ID and its loopback feed.
"""

private struct Arguments {
    let command: String
    var values: [String: String] = [:]
    var switches = Set<String>()

    init(_ input: [String]) throws {
        guard let command = input.first else { throw ReleaseError(usage) }
        self.command = command
        let allowed: Set<String>
        let flags: Set<String>
        switch command {
        case "verify-app":
            allowed = ["--app", "--expected-build", "--public-key-file"]
            flags = []
        case "prepare":
            allowed = ["--app", "--sdk", "--release-root", "--previous-build", "--identity", "--team-id", "--notary-profile", "--asset-url",
                       "--expected-build", "--public-key-file"]
            flags = ["--first-release"]
        case "rehearse":
            allowed = ["--app", "--sdk", "--release-root", "--previous-build", "--test-key"]
            flags = []
        case "check", "check-live":
            allowed = ["--release", "--previous-build", "--asset-url", "--team-id", "--expected-build", "--public-key-file"]
            flags = ["--rehearsal"]
        default: throw ReleaseError(usage)
        }
        var args = input.dropFirst().makeIterator()
        while let option = args.next() {
            if flags.contains(option), switches.insert(option).inserted { continue }
            guard allowed.contains(option), values[option] == nil,
                  let value = args.next(), !value.isEmpty, !value.hasPrefix("--") else {
                throw ReleaseError("Unknown, repeated or missing argument: \(option)\n" + usage)
            }
            values[option] = value
        }
    }

    func argument(_ option: String) throws -> String {
        guard let value = values[option] else { throw ReleaseError("Missing \(option).\n" + usage) }
        return value
    }

    func path(_ option: String) throws -> URL {
        let url = URL(fileURLWithPath: try argument(option)).standardizedFileURL
        return url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent)
    }
}

do {
    if Array(CommandLine.arguments.dropFirst()) == ["--help"] { print(usage); exit(0) }
    var given = Array(CommandLine.arguments.dropFirst())
    if let index = given.firstIndex(of: "--edition") {
        try require(given.indices.contains(index + 1) && given[index + 1] == "beta", "Only Beta supports Sparkle. Staging is local only.")
        given.removeSubrange(index...index + 1)
    }
    try require(matches(appName, #"\ASilkwire( [A-Za-z0-9]{1,20})?\.app\z"#) && !appName.localizedCaseInsensitiveContains("staging"),
                "Expected a Beta app name.")
    let args = try Arguments(given)
    if args.command == "verify-app" {
        let fields = try ReleaseFields(build: args.argument("--expected-build"), keyFile: args.path("--public-key-file"))
        let path = try args.path("--app")
        try checkReleaseFields(path, fields)
        _ = try App(path, rehearsal: false)
        print("PASS \(appName) is ready for prepare")
        exit(0)
    }
    let previous = try buildNumber(args.argument("--previous-build"))
    let rehearsal = args.command == "rehearse" || args.switches.contains("--rehearsal")
    let team = rehearsal ? nil : try args.argument("--team-id")
    if let team { try require(matches(team, #"\A[A-Z0-9]{10}\z"#), "Expected a 10-character Developer ID Team ID.") }
    if rehearsal { try require(args.values["--team-id"] == nil, "A rehearsal never uses a Developer ID team.") }
    // A real release names its build and its public key file; a rehearsal never does.
    let fields = rehearsal ? nil : try ReleaseFields(build: args.argument("--expected-build"), keyFile: args.path("--public-key-file"))
    if rehearsal { try require(args.values["--expected-build"] == nil && args.values["--public-key-file"] == nil,
                               "A rehearsal uses its throwaway key, never --expected-build or --public-key-file.") }
    if let fields { try require(fields.build > previous, "Expected build \(fields.build) must be greater than \(previous).") }
    switch args.command {
    case "prepare", "rehearse":
        let identity = rehearsal ? "-" : try args.argument("--identity")
        if let team {
            try require(matches(identity, #"\A[0-9A-Fa-f]{40}\z"#)
                        || (matches(identity, #"\ADeveloper ID Application: .+ \([A-Z0-9]{10}\)\z"#)
                            && identity.hasSuffix("(\(team))")), "Expected your existing Developer ID Application name or SHA-1.")
        }
        // Before anything else (no lock, download, Keychain or signing): the release fields.
        if let fields { try checkReleaseFields(args.path("--app"), fields) }
        let built = try App(args.path("--app"), rehearsal: rehearsal, asset: args.values["--asset-url"])
        let profile = rehearsal ? nil : try args.argument("--notary-profile")
        let keyFile = rehearsal ? try args.path("--test-key") : nil
        if let keyFile { try direct(keyFile, .typeRegular) }
        try prepare(built, sdk: args.path("--sdk"), root: args.path("--release-root"), previous: previous,
                    team: team, identity: identity, notaryProfile: profile,
                    first: args.switches.contains("--first-release"), testKey: keyFile, fields: fields)
    default:
        let release = try args.path("--release")
        try direct(release, .typeDirectory)
        if let fields { try checkReleaseFields(release.appendingPathComponent(appName), fields) }
        let app = try App(release.appendingPathComponent(appName), rehearsal: rehearsal, asset: args.values["--asset-url"])
        try app.checkBuild(after: previous)
        let updates = release.appendingPathComponent("updates")
        try verifyPackage(app, zip: updates.appendingPathComponent(app.zipName),
                          feed: updates.appendingPathComponent("appcast.xml"),
                          team: team, live: args.command == "check-live", fields: fields)
    }
} catch {
    fputs("FAIL \(error.localizedDescription)\n", stderr)
    exit(1)
}
