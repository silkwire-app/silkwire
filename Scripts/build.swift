#!/usr/bin/env swift
import Foundation
import CryptoKit
import AppKit

import Darwin

enum NativeSandboxState {
    /// Ask the kernel, never an inherited environment flag. A missing API means
    /// no optimization: the normal sandbox launcher must succeed or fail closed.
    static var isSandboxed: Bool {
        guard let library = dlopen("/usr/lib/system/libsystem_sandbox.dylib", RTLD_LAZY) else { return false }
        defer { dlclose(library) }
        guard let symbol = dlsym(library, "sandbox_check") else { return false }
        let check = unsafeBitCast(symbol, to: (@convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32).self)
        return check(getpid(), nil, 0) == 1
    }
    /// Read system-owned toolchain selection, avoiding xcrun/xcodebuild service
    /// discovery inside a command sandbox. These paths grant no permissions.
    static var appleToolchain: (compiler: String, sdk: String, developer: String)? {
        let files = FileManager.default
        let selected = URL(fileURLWithPath: "/var/db/xcode_select_link").resolvingSymlinksInPath()
        let developer = files.fileExists(atPath: selected.path) ? selected : URL(fileURLWithPath: "/Library/Developer/CommandLineTools")
        for (compiler, sdk) in [("Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc", "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"), ("usr/bin/swiftc", "SDKs/MacOSX.sdk")] {
            let executable = developer.appendingPathComponent(compiler), platform = developer.appendingPathComponent(sdk)
            if files.isExecutableFile(atPath: executable.path), files.fileExists(atPath: platform.path) {
                return (executable.path, platform.path, developer.path)
            }
        }
        return nil
    }
}


// Native Apple toolchain only. A verification bundle is separate from the app
// Jason opens and contains explicitly compiled-in synthetic acceptance fixtures.
let files = FileManager.default
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let verification = CommandLine.arguments.contains("--verification")
let preview = CommandLine.arguments.contains("--preview")
let skipSigning = CommandLine.arguments.contains("--skip-signing")
guard !skipSigning || preview else { fputs("--skip-signing requires --preview.\n", stderr); exit(1) }
let stagingFlag = CommandLine.arguments.contains("--staging")
// --beta: Silkwire Beta, its own app (handoffs/claude/prompts/cc1-silkwire-beta.md). Inside it is the
// current app (the SILKWIRE_STAGING features); its identity comes from Info.plist SilkwireEdition = beta.
// Permanent parts (bundle ID app.silkwire.mac, library and caches folders, keychain services, feed)
// contain neither "Beta" nor "Staging". --staging stays exactly as it was.
let beta = CommandLine.arguments.contains("--beta")
let staging = stagingFlag || beta
// Beta only: the name people see and the app file name (the rename test builds "Silkwire").
let betaDisplayName = CommandLine.arguments.first(where: { $0.hasPrefix("--display-name=") }).map { String($0.dropFirst("--display-name=".count)) }
guard betaDisplayName == nil || (beta && betaDisplayName!.range(of: #"\ASilkwire( [A-Za-z0-9]{1,20})?\z"#, options: .regularExpression) != nil && !betaDisplayName!.localizedCaseInsensitiveContains("staging")) else {
    fputs("--display-name is for --beta only, and must be Silkwire or \"Silkwire <word>\". Nothing built.\n", stderr); exit(1)
}
let appDisplayName = beta ? (betaDisplayName ?? "Silkwire Beta") : "Silkwire Staging"
let editionID = beta ? "app.silkwire.mac" : "app.silkwire.staging"
// About shows "Version <day> (<build number>)". Two builds of one day are told apart only by the
// build number, so a build can name its own (digits only); without the flag it stays 1.
let buildNumber = CommandLine.arguments.first(where: { $0.hasPrefix("--build-number=") }).map { String($0.dropFirst("--build-number=".count)) } ?? "1"
guard buildNumber.range(of: "\\A[1-9][0-9]{0,8}\\z", options: .regularExpression) != nil else { fputs("--build-number takes a whole number from 1 to 999999999. Nothing built.\n", stderr); exit(1) }
let remoteTest = CommandLine.arguments.contains("--remote-test")
let namedCandidate = CommandLine.arguments.first(where: { $0.hasPrefix("--remote-test-candidate=") }).map { String($0.dropFirst("--remote-test-candidate=".count)) }
guard namedCandidate == nil || namedCandidate!.range(of: "\\A[A-Za-z0-9-]{1,32}\\z", options: .regularExpression) != nil else { fputs("Use a short alphanumeric private candidate name.\n", stderr); exit(1) }
let remoteTestCandidate = namedCandidate != nil || CommandLine.arguments.contains("--remote-test-candidate")
let privateAppName = "Silkwire Remote Test" + (remoteTestCandidate ? " " + (namedCandidate ?? "Candidate") : "")
guard !remoteTestCandidate || remoteTest else { fputs("--remote-test-candidate requires --remote-test.\n", stderr); exit(1) }
guard !remoteTest || (stagingFlag && !beta) else { fputs("--remote-test requires --staging.\n", stderr); exit(1) }
// One stable signer for every Staging build Jason installs: his Developer ID Application
// certificate (Scripts/sign-staging.swift says why). --sign-identity is the certificate's full
// name or SHA-1; --sign-team-id is his Team ID, which goes into the requirement. Without
// --sign-identity the build stays ad-hoc, as before.
func flagValue(_ name: String) -> String? { CommandLine.arguments.first(where: { $0.hasPrefix(name + "=") }).map { String($0.dropFirst(name.count + 1)) } }
let updaterTest = CommandLine.arguments.contains("--updater-test")
let offscreenRehearsal = CommandLine.arguments.contains("--updater-test-offscreen")
guard !offscreenRehearsal || updaterTest else { fputs("--updater-test-offscreen requires --updater-test.\n", stderr); exit(1) }
let sparkleSDK = flagValue("--sparkle-sdk").map { URL(fileURLWithPath: $0, isDirectory: true) }
let sparkleKey = flagValue("--sparkle-public-key")
let testFeed = flagValue("--updater-test-feed")
let visibleVersion = flagValue("--updater-test-version")
let manualFixture = CommandLine.arguments.contains("--updater-test-manual")
let releaseCandidate = CommandLine.arguments.contains("--release-candidate")
guard !releaseCandidate || (beta && !updaterTest && flagValue("--build-number") != nil) else {
    fputs("--release-candidate needs --beta and an explicit build number, without test flags. Nothing built.\n", stderr)
    exit(1)
}
guard !manualFixture || (beta && updaterTest && sparkleSDK == nil && sparkleKey == nil && testFeed == nil) else {
    fputs("--updater-test-manual requires --beta --updater-test without Sparkle or a feed. Nothing built.\n", stderr)
    exit(1)
}
if sparkleSDK != nil || sparkleKey != nil || releaseCandidate || (updaterTest && !manualFixture) {
    guard beta, !stagingFlag, !remoteTest, let sdk = sparkleSDK, let key = sparkleKey,
          Data(base64Encoded: key)?.count == 32,
          let info = NSDictionary(contentsOf: sdk.appendingPathComponent("Sparkle.framework/Resources/Info.plist")),
          info["CFBundleShortVersionString"] as? String == "2.10.1" else {
        fputs("Sparkle requires the 2.10.1 SDK and an EdDSA public key on Beta only. Nothing built.\n", stderr)
        exit(1)
    }
}
if updaterTest {
    guard flagValue("--sign-identity") == nil,
          manualFixture || testFeed.flatMap({ URL(string: $0) }).map({ url in
              guard let port = url.port, (1...65535).contains(port) else { return false }
              return url.absoluteString == "http://127.0.0.1:\(port)/appcast.xml"
          }) == true,
          let visibleVersion, visibleVersion.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil else {
        fputs("An updater test build needs an explicit visible version and, with Sparkle, a loopback appcast. Nothing built.\n", stderr)
        exit(1)
    }
} else if testFeed != nil || visibleVersion != nil {
    fputs("The test feed and test version require --updater-test. Nothing built.\n", stderr)
    exit(1)
}
let signIdentity = flagValue("--sign-identity"), signTeam = flagValue("--sign-team-id")
func signingRefused(_ message: String, _ code: Int32 = 1) -> Never { fputs(message + " Nothing built.\n", stderr); exit(code) }
if signTeam != nil && signIdentity == nil { signingRefused("--sign-team-id needs --sign-identity.") }
if let signIdentity {
    guard staging, !remoteTest else { signingRefused("--sign-identity is only for --staging or --beta (not --remote-test).") }
    guard let signTeam, signTeam.range(of: "\\A[A-Z0-9]{10}\\z", options: .regularExpression) != nil else {
        signingRefused("--sign-identity needs --sign-team-id=<Jason's 10-character Team ID, in capitals>.")
    }
    let sha1 = signIdentity.range(of: "\\A[0-9A-Fa-f]{40}\\z", options: .regularExpression) != nil
    let developerID = signIdentity.range(of: "\\ADeveloper ID Application: .+ \\([A-Z0-9]{10}\\)\\z", options: .regularExpression) != nil
    guard sha1 || developerID else { signingRefused("--sign-identity takes a Developer ID Application certificate: its full name, \"Developer ID Application: <Name> (<TEAMID>)\", or its SHA-1.") }
    guard sha1 || signIdentity.hasSuffix("(" + signTeam + ")") else { signingRefused("--sign-identity is for another team than --sign-team-id=\(signTeam).") }
    guard !NativeSandboxState.isSandboxed else { signingRefused("--sign-identity needs Jason's login keychain, so it never runs in a sandbox.", 77) }
}
guard [verification, preview, stagingFlag, beta].filter({ $0 }).count <= 1 else {
    fputs("Choose only one of --verification, --preview, --staging or --beta. Nothing built.\n", stderr); exit(1)
}
let output = root.appendingPathComponent(verification ? "output/verification" : updaterTest ? "output/updater-tests/" + (beta ? "beta-" : "") + buildNumber : beta ? "output/beta" + (betaDisplayName.map { "-" + $0.replacingOccurrences(of: " ", with: "-") } ?? "") : staging ? "output/staging" : preview ? "output/preview" : "output/release")
let app = output.appendingPathComponent(verification ? "Silkwire Verification.app" : remoteTest ? privateAppName + ".app" : staging ? appDisplayName + ".app" : preview ? "Silkwire Preview.app" : "Silkwire Dev.app")
let contents = app.appendingPathComponent("Contents"), resources = contents.appendingPathComponent("Resources")
func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil, quiet: Bool = false) throws {
    let job = Process(); job.executableURL = URL(fileURLWithPath: executable); job.arguments = arguments; job.currentDirectoryURL = root
    if let environment { job.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new } }
    if quiet { job.standardOutput = FileHandle.nullDevice }
    try job.run(); job.waitUntilExit()
    guard job.terminationStatus == 0 else { throw NSError(domain: "Silkwire.Build", code: Int(job.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "Apple toolchain step failed: \(executable)"]) }
}
// Names the step being run, straight to stderr, so a build cut off partway says where it stopped.
func announce(_ step: String) { fputs(step + "\n", stderr) }
func sha(_ data: Data) -> String { SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined() }
do {
    guard !NSWorkspace.shared.runningApplications.contains(where: { $0.bundleURL?.standardizedFileURL == app.standardizedFileURL }) else {
        throw NSError(domain: "Silkwire.Build", code: 8, userInfo: [NSLocalizedDescriptionKey: "Refusing to replace a running app. Quit that private app yourself or build a separate candidate."])
    }
    let revisionJob = Process(), revisionPipe = Pipe()
    revisionJob.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    revisionJob.arguments = ["rev-parse", "--verify", "HEAD"]
    revisionJob.currentDirectoryURL = root; revisionJob.standardOutput = revisionPipe
    try revisionJob.run()
    let revision = String(data: revisionPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    revisionJob.waitUntilExit()
    guard revisionJob.terminationStatus == 0, revision.count == 40, revision.allSatisfy({ $0.isHexDigit }) else {
        throw NSError(domain: "Silkwire.Build", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not identify the source Git revision; nothing built."])
    }
    // Candidate identity for Jason's Staging install: a digest of every tracked and
    // untracked, non-ignored source file as built, so an app built from uncommitted
    // workspace edits can be matched to the commit that later records them. The same
    // algorithm is StagingInstaller.sourceDigest; keep both identical.
    func git(_ arguments: [String]) throws -> Data {
        let job = Process(), pipe = Pipe(); job.executableURL = URL(fileURLWithPath: "/usr/bin/git"); job.arguments = arguments
        job.currentDirectoryURL = root; job.standardOutput = pipe; job.standardError = FileHandle.nullDevice
        try job.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); job.waitUntilExit()
        guard job.terminationStatus == 0 else { throw NSError(domain: "Silkwire.Build", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not inventory source files; nothing built."]) }
        return data
    }
    let inventory = Set(try git(["ls-files", "-z", "--cached", "--others", "--exclude-standard"]).split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
    var digestInput = Data()
    for path in inventory.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
        let url = root.appendingPathComponent(path)
        guard let kind = try? files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType else { continue }
        let content = kind == .typeSymbolicLink ? Data(("link:" + ((try? files.destinationOfSymbolicLink(atPath: url.path)) ?? "")).utf8) : kind == .typeRegular ? try Data(contentsOf: url) : Data("special".utf8)
        digestInput.append(Data(path.utf8)); digestInput.append(0); digestInput.append(Data(sha(content).utf8)); digestInput.append(10)
    }
    let sourceDigest = sha(digestInput)
    let sourceStatus = try git(["status", "--porcelain=v1", "--untracked-files=all"]).isEmpty ? "clean" : "modified"
    if staging && sourceStatus != "clean" {
        throw NSError(domain: "Silkwire.Build", code: 5, userInfo: [NSLocalizedDescriptionKey: beta ? "Commit the source before building Silkwire Beta. A Beta build must come from an exact commit." : "Commit or checkpoint the Staging source before building. Installed Staging builds must retain their exact committed source."])
    }
    try files.createDirectory(at: output, withIntermediateDirectories: true)
    // Never overlay an older bundle: retain it outside the new package.
    if files.fileExists(atPath: app.path) {
        let retained = output.appendingPathComponent("previous-\(UUID().uuidString).app")
        try files.moveItem(at: app, to: retained)
    }
    try files.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
    try files.createDirectory(at: resources, withIntermediateDirectories: true)
    let assets = root.appendingPathComponent("Resources/Assets")
    let palette = root.appendingPathComponent("Resources/Compiled/macOS")
    let manifest = try JSONSerialization.jsonObject(with:Data(contentsOf:palette.appendingPathComponent("BrandAssets.json"))) as? [String:Any]
    let catalog = assets.appendingPathComponent("Colors.xcassets")
    guard let expected = manifest?["sourceFiles"] as? [String:String],
          let enumerator = files.enumerator(at:catalog,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey]) else { throw CocoaError(.fileReadCorruptFile) }
    var actual: [String:String] = [:]
    for case let file as URL in enumerator {
        let values = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
        if values.isRegularFile == true { actual["Colors.xcassets/"+String(file.path.dropFirst(catalog.path.count+1))] = sha(try Data(contentsOf:file)) }
    }
    actual["SilkwireAppIcon-1024.png"] = sha(try Data(contentsOf:assets.appendingPathComponent("SilkwireAppIcon-1024.png")))
    let iconData = try Data(contentsOf:palette.appendingPathComponent("Silkwire.icns"))
    let compiled = manifest?["compiledFiles"] as? [String:String] ?? [:]
    let paletteData = try Data(contentsOf:palette.appendingPathComponent("Assets.car"))
    guard expected == actual, Set(compiled.keys) == Set(["Assets.car","Silkwire.icns"]), compiled["Assets.car"] == sha(paletteData), compiled["Silkwire.icns"] == sha(iconData), manifest?["minimumOS"] as? String == "14.0" else {
        throw NSError(domain:"Silkwire.Build",code:2,userInfo:[NSLocalizedDescriptionKey:"Native brand resource source/artifact mismatch. Run swift Scripts/regenerate-brand-assets.swift in the trusted asset-authoring workspace; review its source and generated resource diff."])
    }
    // Exercise release optimization in acceptance too: debug-only performance
    // numbers do not describe the app being delivered.
    #if arch(arm64)
    let architecture = "arm64"
    #else
    let architecture = "x86_64"
    #endif
    // There are no external Swift packages. Invoke the supported Apple compiler
    // directly with a local module cache: no package-manifest/global-cache or
    // shared build-service authority is needed inside the Builder sandbox.
    // Package.swift remains available for Xcode indexing/source navigation.
    let source = root.appendingPathComponent("Sources/Silkwire")
    let sources = try files.contentsOfDirectory(at:source, includingPropertiesForKeys:nil).filter { $0.pathExtension == "swift" }.map(\.path).sorted()
    let moduleCache = output.appendingPathComponent("ModuleCache")
    try files.createDirectory(at:moduleCache, withIntermediateDirectories:true)
    guard let toolchain = NativeSandboxState.appleToolchain else { throw NSError(domain: "Silkwire.Build", code: 2, userInfo: [NSLocalizedDescriptionKey: "Selected Apple Swift compiler/SDK is unavailable. Nothing installed."]) }
    var arguments = ["-sdk",toolchain.sdk,updaterTest ? "-Onone" : "-O","-whole-module-optimization","-parse-as-library","-swift-version","5","-target",architecture + "-apple-macosx14.0","-module-cache-path",moduleCache.path,
                     "-framework","SwiftUI","-framework","AppKit","-framework","UserNotifications","-framework","CryptoKit"]
    if verification { arguments += ["-D","SILKWIRE_TESTING"] }
    if staging { arguments += ["-D","SILKWIRE_STAGING"] }
    if updaterTest { arguments += ["-D", "SILKWIRE_UPDATER_TEST"] }
    if offscreenRehearsal { arguments += ["-D", "SILKWIRE_OFFSCREEN_REHEARSAL"] }
    if let sparkleSDK {
        arguments += ["-D", "SILKWIRE_SPARKLE", "-F", sparkleSDK.path, "-framework", "Sparkle",
                      "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]
        let frameworks = contents.appendingPathComponent("Frameworks")
        try files.createDirectory(at: frameworks, withIntermediateDirectories: false)
        // Preserve framework symlinks and omit Finder metadata, which codesign rejects.
        try run("/usr/bin/ditto", ["--norsrc", sparkleSDK.appendingPathComponent("Sparkle.framework").path,
                                 frameworks.appendingPathComponent("Sparkle.framework").path])
    }
    // macOS refuses nested sandbox_apply. Compiler macro subprocesses already
    // inherit Builder's outer no-network/private-write profile. Disable only
    // the compiler's redundant nested sandbox, never the host command boundary.
    if NativeSandboxState.isSandboxed { arguments += ["-disable-sandbox"] }
    announce("Compiling Silkwire")
    try run(toolchain.compiler, arguments + sources + ["-o",contents.appendingPathComponent("MacOS/Silkwire").path])
    try paletteData.write(to:resources.appendingPathComponent("Assets.car"))
    try files.copyItem(at: assets.appendingPathComponent("silkwire-lockup-chrome.png"), to: resources.appendingPathComponent("silkwire-lockup.png"))
    try files.copyItem(at: assets.appendingPathComponent("Fonts"), to: resources.appendingPathComponent("Fonts"))
    try iconData.write(to:resources.appendingPathComponent("Silkwire.icns"))
    let notices = resources.appendingPathComponent("Notices")
    try files.createDirectory(at: notices, withIntermediateDirectories: true)
    func copyNotice(_ from: URL, _ name: String) throws {
        guard files.isReadableFile(atPath: from.path), let text = try? String(contentsOf: from, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(domain: "Silkwire.Build", code: 9, userInfo: [NSLocalizedDescriptionKey: "The app is missing a required license file (\(name)). Nothing built."])
        }
        try files.copyItem(at: from, to: notices.appendingPathComponent(name))
    }
    try copyNotice(root.appendingPathComponent("LICENSE"), "LICENSE")
    try copyNotice(root.appendingPathComponent("NOTICE"), "NOTICE")
    try copyNotice(root.appendingPathComponent("Resources/Assets/Fonts/OFL.txt"), "OFL.txt")
    try files.createDirectory(at: resources.appendingPathComponent("About"), withIntermediateDirectories: true)
    let teamFile = root.appendingPathComponent("Resources/About/team.json")
    guard files.isReadableFile(atPath: teamFile.path) else {
        throw NSError(domain: "Silkwire.Build", code: 9, userInfo: [NSLocalizedDescriptionKey: "The app is missing the team file (team.json). Nothing built."])
    }
    try files.copyItem(at: teamFile, to: resources.appendingPathComponent("About/team.json"))
    if let sparkleSDK {
        let framework = sparkleSDK.appendingPathComponent("Sparkle.framework")
        // The Sparkle 2.10.1 SDK keeps its license at the SDK root; the framework itself has none.
        // Without the root, every Sparkle build (Beta releases, updater rehearsals) stopped here.
        let candidates = ["LICENSE", "LICENSE.txt", "License.txt"].flatMap { name in
            [sparkleSDK, framework, framework.appendingPathComponent("Resources"), framework.appendingPathComponent("Versions/B"), framework.appendingPathComponent("Versions/B/Resources")].map { $0.appendingPathComponent(name) }
        }
        guard let found = candidates.first(where: { files.isReadableFile(atPath: $0.path) }) else {
            throw NSError(domain: "Silkwire.Build", code: 9, userInfo: [NSLocalizedDescriptionKey: "The app is missing a required license file (Sparkle). Nothing built."])
        }
        try copyNotice(found, "Sparkle-LICENSE")
    }
    var info: [String: Any] = ["CFBundleExecutable":"Silkwire", "CFBundleIdentifier":verification ? "app.silkwire.verification" : staging ? editionID : preview ? "app.silkwire.native.preview" : "app.silkwire.native.ready.preview", "CFBundleName":verification ? "Silkwire Verification" : staging ? appDisplayName : preview ? "Silkwire Preview" : "Silkwire Dev", "CFBundleDisplayName":staging ? appDisplayName : preview ? "Silkwire Preview" : "Silkwire", "CFBundleVersion":buildNumber, "CFBundleShortVersionString":"0.1", "CFBundlePackageType":"APPL", "LSMinimumSystemVersion":"14.0", "CFBundleIconFile":"Silkwire.icns", "NSAccentColorName":"AccentColor", "NSHighResolutionCapable":true, "SilkwireGitRevision":revision, "SilkwireSourceDigest":sourceDigest, "SilkwireSourceStatus":sourceStatus]
    if updaterTest { info["CFBundleIdentifier"] = editionID + ".updater-test"; info["NSHumanReadableCopyright"] = "Disposable Silkwire updater rehearsal" }
    if offscreenRehearsal { info["LSUIElement"] = true }
    if let key = sparkleKey {
        info["SUFeedURL"] = updaterTest ? testFeed! : "https://silkwire.si/updates/appcast.xml"
        info["SUPublicEDKey"] = key
        info["SURequireSignedFeed"] = true
        info["SUVerifyUpdateBeforeExtraction"] = true
        info["SUEnableAutomaticChecks"] = true
        info["SUAllowsAutomaticUpdates"] = false
        if updaterTest {
            info["NSAppTransportSecurity"] = ["NSAllowsLocalNetworking": true]
        }
    }
    if remoteTest {
        info["CFBundleIdentifier"] = "app.silkwire.remote-test"
        let name = privateAppName
        info["CFBundleName"] = name; info["CFBundleDisplayName"] = name
        let privateLibrary = output.appendingPathComponent("RemoteTest/Library")
        let marker = privateLibrary.appendingPathComponent("private-remote-test.txt")
        let label = "Silkwire private remote test library v1\n"
        guard privateLibrary.resolvingSymlinksInPath().path == privateLibrary.path else { throw NSError(domain: "Silkwire.Build", code: 7, userInfo: [NSLocalizedDescriptionKey: "Private test storage must not be linked."]) }
        if files.fileExists(atPath: privateLibrary.path) {
            guard (try? String(contentsOf: marker, encoding: .utf8)) == label else { throw NSError(domain: "Silkwire.Build", code: 7, userInfo: [NSLocalizedDescriptionKey: "Refusing existing unmarked test library."]) }
        } else {
            try files.createDirectory(at: privateLibrary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try label.write(to: marker, atomically: true, encoding: .utf8)
        }
        info["SilkwireRemoteTestLibrary"] = privateLibrary.path
    }
    // The edition is the app's identity (AppEdition). Beta's Info.plist names nothing of Staging's
    // and carries no agent-test keys; the release checker refuses either.
    if staging { info["SilkwireEdition"] = beta ? "beta" : "staging" }
    if staging && !beta { info["SilkwireEnvironment"] = "staging"; info["SilkwireAgentTestProtocol"] = 2; info["SilkwireAgentTestBuildTripSupport"] = 1; info["SilkwireAgentTestOffscreenSupport"] = 1; info["SilkwireAgentTestSameProjectSupport"] = 1; info["SilkwireUpdateBlockerCheck"] = 1 }
    // Date-based version (Jason's choice): the day it was built, plus the exact build time.
    if staging { info["SilkwireLibraryFormat"] = "sqlite-3-workspace-5" }
    let builtAt = Date(), day = DateFormatter(); day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy.MM.dd"
    info["CFBundleShortVersionString"] = visibleVersion ?? day.string(from: builtAt); info["SilkwireBuiltAt"] = ISO8601DateFormatter().string(from: builtAt)
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
    if staging {
        if !remoteTest {
        let helpers = contents.appendingPathComponent("Helpers")
        try files.createDirectory(at: helpers, withIntermediateDirectories: true)
        let helper = helpers.appendingPathComponent(beta ? "silkwire-update-helper" : "silkwire-staging-installer")
        // The helper says which build it belongs to, in an Info.plist inside its own binary: an app
        // checking a downloaded update refuses a helper from another edition, protocol or build.
        let helperInfo = output.appendingPathComponent("helper-Info.plist")
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": (info["CFBundleIdentifier"] as? String ?? "") + ".update-helper",
            "SilkwireEdition": info["SilkwireEdition"] as? String ?? "", "SilkwireHelperProtocol": 1,
            "SilkwireGitRevision": info["SilkwireGitRevision"] as? String ?? "", "SilkwireBuiltAt": info["SilkwireBuiltAt"] as? String ?? ""] as [String: Any],
            format: .xml, options: 0).write(to: helperInfo, options: .atomic)
        announce("Compiling the installer helper")
        let testFlags = offscreenRehearsal ? ["-D", "SILKWIRE_UPDATER_TEST", "-D", "SILKWIRE_OFFSCREEN_REHEARSAL",
            root.appendingPathComponent("Sources/Silkwire/AgentTestOffscreen.swift").path] : (updaterTest ? ["-D", "SILKWIRE_UPDATER_TEST"] : [])
        // The helper uses macros too (@TaskLocal), so it needs the same nested-sandbox rule.
        // Same oldest macOS as the app. Without -target the helper needs this Mac's macOS, and on an
        // older one it can't start, so every in-app update stops (Beta builds 18 and 19).
        try run(toolchain.compiler, (NativeSandboxState.isSandboxed ? ["-disable-sandbox"] : []) + ["-sdk", toolchain.sdk, "-target", "arm64-apple-macosx14.0", "-D", "SILKWIRE_INSTALLER_HELPER", "-O", "-parse-as-library", "-module-cache-path", moduleCache.path,
            root.appendingPathComponent("Sources/Silkwire/StagingInstaller.swift").path, root.appendingPathComponent("Sources/Silkwire/AppEdition.swift").path]
            // The helper runs outside the bundle (no Info.plist): it is built for its edition.
            + (beta ? ["-D", "SILKWIRE_HELPER_BETA"] : [])
            // The helper installs only through the app's exclusive host lane.
            + testFlags
            + ["StagingFirstLaunch", "StagingInstallLane", "StagingUpdateProgress", "StagingUpdateHolds", "StagingInstallWorkload", "HostExecutionCoordinator", "PhysicalWorkOwnership", "HostLocalExecutionEvidence", "HostPrivateExecutionCleanup"].map { root.appendingPathComponent("Sources/Silkwire/\($0).swift").path }
            + [root.appendingPathComponent("Tools/StagingInstallerMain.swift").path, "-o", helper.path]
            + ["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", helperInfo.path])
        try run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", helper.path])
        }
        if beta {
            // Beta carries its licence and notices, and no copy of its source (the source is public).
            for name in ["LICENSE", "NOTICE"] { try files.copyItem(at: root.appendingPathComponent(name), to: resources.appendingPathComponent(name)) }
        } else {
        let retained = resources.appendingPathComponent("Source")
        try files.createDirectory(at: retained, withIntermediateDirectories: true)
        announce("Preparing the source packer")
        // Compile the same bounded snapshot codec used by recovery; no history or external sidecar.
        let snapshotTool = output.appendingPathComponent("source-snapshot-tool")
        try run(toolchain.compiler, ["-sdk", toolchain.sdk, "-parse-as-library", "-module-cache-path", moduleCache.path,
            root.appendingPathComponent("Sources/Silkwire/SourceSnapshot.swift").path,
            root.appendingPathComponent("Tools/SourceSnapshotMain.swift").path, "-o", snapshotTool.path])
        announce("Packing the source")
        try run(snapshotTool.path, [root.path, revision, sourceDigest, retained.path])
        }
        announce("Checking the source is unchanged")
        // Detect edits during compilation instead of attaching a misleading source archive.
        guard try git(["status", "--porcelain=v1", "--untracked-files=all"]).isEmpty,
              String(decoding: try git(["rev-parse", "HEAD"]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == revision else {
            throw NSError(domain: "Silkwire.Build", code: 6, userInfo: [NSLocalizedDescriptionKey: "Source changed during the build. Checkpoint and rebuild before review."])
        }
    }
    if !skipSigning {
        announce("Signing the app")
        try run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", app.path])
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }
    if let signIdentity, let signTeam {
        // Re-sign helper and app with Developer ID, then prove only signatures changed.
        try run("/usr/bin/swift", [root.appendingPathComponent("Scripts/sign-staging.swift").path, "--identity=" + signIdentity, "--team-id=" + signTeam, app.path])
    }
    print(app.path)
} catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
