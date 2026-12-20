#!/usr/bin/env swift
import Foundation
import CryptoKit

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

import Darwin

let files = FileManager.default
let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
let output = root.appendingPathComponent("output/tests")
let nativeAcceptance = ["NativeEveSocketTests", "NativePasteboardTests", "NativeBookmarkTests", "TrustedWorkspaceTests", "TrustedRoomTests", "TransferTests", "ReviewedIntegrationTests", "RecursiveWorkspaceTests"]
var testEnvironment = ProcessInfo.processInfo.environment
/// A suite exits with this code when it deliberately did not run (automake's SKIP convention).
let skippedExit: Int32 = 77
func run(_ arguments: [String], log: FileHandle? = nil) throws {
    let job = Process(); job.executableURL = URL(fileURLWithPath: arguments[0]); job.arguments = Array(arguments.dropFirst()); job.currentDirectoryURL = root
    job.environment = testEnvironment
    if let log { job.standardOutput = log; job.standardError = log }
    try job.run(); job.waitUntilExit()
    guard job.terminationStatus == 0 else { throw NSError(domain:"Silkwire.Tests", code:Int(job.terminationStatus), userInfo:[NSLocalizedDescriptionKey:"Test gate failed: \(arguments.first ?? "")"]) }
}
/// Do not inherit fixture storage under ~/Library/Application Support from the
/// app. Accept a canonical inherited TMPDIR only inside OS temporary storage;
/// otherwise use the canonical OS temporary parent. Never use the /tmp link as a path.
func fixtureDirectory() throws -> URL {
    // Do not use confstr here: it can echo the protected inherited TMPDIR.
    func canonical(_ url: URL) throws -> URL {
        guard let path = realpath(url.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }
    let system = try canonical(URL(fileURLWithPath: "/private/tmp"))
    let inherited = try canonical(ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) } ?? files.temporaryDirectory)
    let path = inherited.path
    let parent = path == system.path || path.hasPrefix(system.path + "/") || path.hasPrefix("/private/var/folders/") ? inherited : system
    var template = Array(parent.appendingPathComponent("Silkwire-Test-Fixtures-XXXXXX").path.utf8CString)
    guard let made = mkdtemp(&template) else {
        throw NSError(domain: "Silkwire.Tests", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Cannot create an allowed fixture root outside protected app data. Update the workspace TMPDIR host or use a host permitted to create OS temporary fixtures."])
    }
    return try canonical(URL(fileURLWithPath: String(cString: made)))
}
/// Test isolation (TestIsolation.swift): one fresh synthetic storage root per suite process, made
/// inside the fixture root (an OS temporary folder), mode 0700, holding only its marker and empty
/// home and temporary folders. The suite's first line checks it before anything else runs; if it is
/// missing or unusable the suite STOPS. The marker text must match TestIsolation.marker(token:).
func isolatedRoot(in parent: URL, suite: String) throws -> (root: URL, token: String) {
    var template = Array(parent.appendingPathComponent(suite + "-XXXXXX").path.utf8CString)
    guard let made = mkdtemp(&template), let real = realpath(made, nil) else {
        throw NSError(domain: "Silkwire.Tests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot create a fresh synthetic storage root for \(suite). The suite did not run."])
    }
    defer { free(real) }
    let root = URL(fileURLWithPath: String(cString: real), isDirectory: true)
    let token = UUID().uuidString
    let marker = "Silkwire synthetic test storage v1\n" + token + "\n"
    let fd = open(root.appendingPathComponent("SILKWIRE-SYNTHETIC-ROOT").path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw NSError(domain: "Silkwire.Tests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot mark the synthetic storage root for \(suite)."]) }
    let bytes = Array(marker.utf8)
    let written = write(fd, bytes, bytes.count); close(fd)
    guard written == bytes.count, mkdir(root.appendingPathComponent("Home").path, 0o700) == 0, mkdir(root.appendingPathComponent("tmp").path, 0o700) == 0 else {
        throw NSError(domain: "Silkwire.Tests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot prepare the synthetic storage root for \(suite)."])
    }
    return (root, token)
}
/// Suites that launch WebKit. Its helpers start through launchd, outside the test process and any
/// sandbox, so their storage and network can't be confined. They are reported unavailable, not run.
let webKitSuites: Set<String> = ["WebInspectionWorkerTests", "WebInspectionLiveTests", "TeammateRoomTests", "AriadneWebKitTests", "AriadneFolderWebKitTests", "FileLinksWebKitTests"]
do {
    let requested = Array(CommandLine.arguments.dropFirst()).filter { !["--reuse-core", "--native-acceptance", "--offscreen"].contains($0) }
    guard !CommandLine.arguments.contains("--native-acceptance") || requested.isEmpty else { throw NSError(domain: "Silkwire.Tests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Use --native-acceptance without additional suite names."]) }
    let names = CommandLine.arguments.contains("--native-acceptance") ? nativeAcceptance : requested.isEmpty ? ["StorageTests","ProjectTests","RefinementTests","WorkroomTests","PerformanceTests","RoomTests"] : requested
    guard names.allSatisfy({ $0.range(of: "^[A-Za-z][A-Za-z0-9]*Tests$", options: .regularExpression) != nil }) else { throw CocoaError(.fileReadInvalidFileName) }
    let fixtures = try fixtureDirectory()
    testEnvironment["TMPDIR"] = fixtures.path + "/"
    testEnvironment["SILKWIRE_DEV_DATA"] = fixtures.appendingPathComponent("development-library").path
    testEnvironment["GIT_CONFIG_GLOBAL"] = "/dev/null"; testEnvironment["GIT_CONFIG_NOSYSTEM"] = "1"; testEnvironment["GIT_TERMINAL_PROMPT"] = "0"
    print("Canonical synthetic fixture root: " + fixtures.path)
    // Evidence for test isolation: the home this runner (and the compiler it starts) resolves.
    print("Runner home: \(files.homeDirectoryForCurrentUser.path) (NSHomeDirectory \(NSHomeDirectory()); HOME \(testEnvironment["HOME"] ?? "unset"); CFFIXED_USER_HOME \(testEnvironment["CFFIXED_USER_HOME"] ?? "unset"))")
    try files.createDirectory(at:output, withIntermediateDirectories:true)
    let resultDirectory = output.appendingPathComponent("results/" + UUID().uuidString)
    try files.createDirectory(at: resultDirectory, withIntermediateDirectories: true)
    print("Per-suite results: " + resultDirectory.path)
    let source = root.appendingPathComponent("Sources/Silkwire")
    let sources = try files.contentsOfDirectory(at:source, includingPropertiesForKeys:nil).filter { $0.pathExtension == "swift" && $0.lastPathComponent != "SilkwireApp.swift" }.map(\.path).sorted()
    // Scripts/isolated-test.sh points module caches inside its run-private TMPDIR; otherwise the checkout's output.
    let moduleCache = ProcessInfo.processInfo.environment["CLANG_MODULE_CACHE_PATH"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
        ?? output.appendingPathComponent("ModuleCache")
    try files.createDirectory(at: moduleCache, withIntermediateDirectories: true)
    guard let toolchain = NativeSandboxState.appleToolchain else { throw NSError(domain: "Silkwire.Tests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Selected Apple Swift compiler/SDK is unavailable. Nothing installed."]) }
    let compiler = [toolchain.compiler, "-sdk", toolchain.sdk, "-module-cache-path", moduleCache.path] + (NativeSandboxState.isSandboxed ? ["-disable-sandbox"] : [])
        // Test builds use a private per-process ownership registry (HostOwnershipDefault).
        + ["-D", "SILKWIRE_TEST_HARNESS"]
    var fingerprintInput = Data(compiler.joined(separator: "\n").utf8)
    for path in sources { fingerprintInput.append(Data(path.utf8)); fingerprintInput.append(try Data(contentsOf: URL(fileURLWithPath: path))) }
    let fingerprint = SHA256.hash(data: fingerprintInput).map { String(format: "%02x", $0) }.joined()
    let fingerprintFile = output.appendingPathComponent("core-source.sha256")
    let reuse = CommandLine.arguments.contains("--reuse-core")
    if reuse {
        guard (try? String(contentsOf: fingerprintFile, encoding: .utf8)) == fingerprint,
              files.fileExists(atPath: output.appendingPathComponent("libSilkwireCore.dylib").path) else {
            throw NSError(domain: "Silkwire.Tests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cached test core does not match current sources/options. Run again without --reuse-core."])
        }
    } else {
        try run(compiler + ["-O","-parse-as-library","-swift-version","5","-enable-testing","-emit-library","-emit-module","-module-name","SilkwireCore","-emit-module-path",output.appendingPathComponent("SilkwireCore.swiftmodule").path] + sources + ["-o",output.appendingPathComponent("libSilkwireCore.dylib").path])
        try fingerprint.write(to: fingerprintFile, atomically: true, encoding: .utf8)
    }
    print("Test core SHA-256: " + fingerprint + (reuse ? " (verified cache)" : " (compiled)"))
    // Every requested suite runs after failures. Keep the complete compiler and
    // executable output for each suite, including a signal-derived exit code.
    var results: [[String: Any]] = []
    for name in names {
        let started = Date()
        let file = root.appendingPathComponent("Tests/\(name).swift")
        let fixture = output.appendingPathComponent("\(name).swift")
        let executable = output.appendingPathComponent(name).path
        let logURL = resultDirectory.appendingPathComponent(name + ".log")
        guard files.createFile(atPath: logURL.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let log = try FileHandle(forWritingTo: logURL)
        var status: Int32 = 0
        var executed = false
        var unavailable = false
        do {
            if webKitSuites.contains(name) {
                unavailable = true
                throw NSError(domain: "Silkwire.Tests", code: Int(skippedExit), userInfo: [NSLocalizedDescriptionKey: "UNAVAILABLE in tests: this suite launches WebKit, whose helpers run outside the test process and can't be confined. Not run."])
            }
            var body = try String(contentsOf:file, encoding:.utf8)
            // Test isolation: the suite's first line checks its synthetic storage root (or STOPS),
            // before any store, recovery, briefing, setup, preferences user or helper exists.
            guard let entry = body.range(of: "@main"),
                  let main = body.range(of: "static func main\\(\\)[^{]*\\{", options: .regularExpression, range: entry.upperBound..<body.endIndex) else {
                throw NSError(domain: "Silkwire.Tests", code: 2, userInfo: [NSLocalizedDescriptionKey: "No @main entry to put the test-isolation gate in. The suite did not run."])
            }
            var prologue = "\n TestIsolation.gate()\n"
            if CommandLine.arguments.contains("--offscreen"), body[main].hasPrefix("static func main"),
               body[body.startIndex..<main.lowerBound].hasSuffix("@MainActor ") {
                prologue += " guard AgentTestOffscreen.install() else { fatalError(\"REFUSED offscreen installation\") }; print(\"OFFSCREEN RULES INSTALLED before suite body\")\n"
            }
            body.insert(contentsOf: prologue, at: main.upperBound)
            try ("@testable import SilkwireCore\n" + body).write(to:fixture, atomically:true, encoding:.utf8)
            var inputPaths = [fixture.path]
            if ["RefusalWindowTests", "RoomRecoveryWindowTests", "HonestRoundOneTests", "HonestStatusShotsTests", "FeaturesRenderTests", "SettingsRedesign4ShotsTests", "WorkbenchRedesignShotsTests", "WorkbenchClickTests",
                "WorkbenchRoomyTests", "WorkbenchRoomyShotsTests", "WorkbenchRoomy2ShotsTests", "WorkbenchRoomy3Tests",
                "RepliesStayReproTests", "MessageLinksReproTests", "ReadingWhileReplyingTests", "ReplyPlaceWindowTests", "QuietMachineryWindowTests", "FileLinksTests", "WorkbenchRoomy3ShotsTests", "NextBuildShotsTests", "AlexandriaCleanupTests", "AlexandriaCleanupShotsTests", "WorkbenchAlexandriaTests", "TypingSmoothTests", "PanelsOneTests", "PanelsEscTests", "PanelsWidthTests", "PanelsEscRealTests", "PanelsComposerEscTests", "RoomLightsTests", "RoomSearchShotsTests", "OnboardingPolishShotsTests", "OnboardingFiveStepsShotsTests", "TeammateNamesShotsTests", "FirstDayTidyShotsTests", "JasonShapeShotsTests", "BetaNameDisclosureTests", "BetaSafeDefaultsTests", "MidnightPaletteShotsTests", "AppearanceFollowTests", "PolishOneShotsTests", "PolishOneTests", "PolishFourTests", "PolishFourShotsTests", "ForgeNextBuildShotsTests", "SidebarUsageShotsTests", "SidebarAriShotsTests", "SidebarRowsShotsTests", "SidebarBeta14ShotsTests", "SidebarFixTwoShotsTests", "QuestionsPolishShotsTests", "QuestionsPolishClickTests", "AriadneTests", "AriadneSavedPagesTests", "DayDividersShotsTests", "RoomFixesSidebarTests", "PanelsRealDragTests", "AppearanceFirstLaunchDarkTests", "AppearancePickerRepaintTests", "OneOnOneProjectTests", "Beta16RelaunchTests", "Beta16CombinedShotsTests", "Beta16TwoProcessRestartTests", "Beta16PolishTests", "Beta16PolishShotsTests", "TypingFocusTests", "SidebarBuildTests", "SidebarNamesTests", "Beta17AriadneWidthTests", "Beta17PolishShotsTests", "PillCrowdingTests", "SidebarBuildShotsTests"].contains(name) {
                // Compile the actual room view and the application layout with the test executable.
                let appView = resultDirectory.appendingPathComponent("WorkbenchAppView.swift")
                let sourceText = try String(contentsOf: source.appendingPathComponent("SilkwireApp.swift"), encoding: .utf8)
                let shim = name == "HonestRoundOneTests" ? try String(contentsOf: root.appendingPathComponent("Tests/HonestRoundOneAppShim.swift"), encoding: .utf8) : ""
                try ("@testable import SilkwireCore\n" + sourceText + "\n" + shim).write(to: appView, atomically: true, encoding: .utf8)
                inputPaths.append(appView.path)
            }
            try run(compiler + ["-Onone","-parse-as-library","-swift-version","5","-I",output.path,"-L",output.path,"-lSilkwireCore","-Xlinker","-rpath","-Xlinker",output.path] + inputPaths + ["-o",executable], log: log)
            let isolated = try isolatedRoot(in: fixtures, suite: name)
            var suiteEnvironment = testEnvironment
            suiteEnvironment["SILKWIRE_ISOLATED_ROOT"] = isolated.root.path
            suiteEnvironment["SILKWIRE_ISOLATED_TOKEN"] = isolated.token
            suiteEnvironment["SILKWIRE_SOURCE_CHECKOUT"] = root.path
            suiteEnvironment["HOME"] = isolated.root.appendingPathComponent("Home").path
            suiteEnvironment["CFFIXED_USER_HOME"] = isolated.root.appendingPathComponent("Home").path
            suiteEnvironment["TMPDIR"] = isolated.root.appendingPathComponent("tmp").path + "/"
            suiteEnvironment["SILKWIRE_DEV_DATA"] = isolated.root.appendingPathComponent("Library").path
            try log.write(contentsOf: Data("Synthetic storage root: \(isolated.root.path)\n".utf8))
            let test = Process(); test.executableURL = URL(fileURLWithPath:executable); test.currentDirectoryURL = root
            test.environment = suiteEnvironment; test.standardOutput = log; test.standardError = log
            try test.run(); executed = true
            let deadline = max(1, Double(testEnvironment["SILKWIRE_TEST_DEADLINE_SECONDS"] ?? "480") ?? 480)
            let completed = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                if completed.wait(timeout: .now() + deadline) == .timedOut, test.isRunning {
                    try? log.write(contentsOf: Data("TEST DEADLINE EXPIRED after \(deadline)s; timeout is a failure.\n".utf8))
                    test.terminate()
                }
            }
            test.waitUntilExit(); completed.signal()
            status = test.terminationReason == .uncaughtSignal ? 128 + test.terminationStatus : test.terminationStatus
        } catch {
            try log.write(contentsOf: Data("\(name): \(error.localizedDescription)\n".utf8))
            status = unavailable ? skippedExit : -1
        }
        try log.close()
        let data = try Data(contentsOf: logURL)
        print(String(decoding: data, as: UTF8.self), terminator: "")
        // Exit 77 means the suite chose not to run (for example, live providers
        // not enabled). It is recorded and reported as skipped, never as passed.
        let skipped = (executed && status == skippedExit) || unavailable
        results.append(["suite": name, "exitCode": status, "executed": executed, "skipped": skipped, "unavailable": unavailable, "seconds": Date().timeIntervalSince(started), "log": logURL.lastPathComponent, "logSHA256": SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()])
        let receipt: [String: Any] = ["coreSHA256": fingerprint, "fixtureRoot": fixtures.path, "results": results]
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: resultDirectory.appendingPathComponent("results.json"), options: .atomic)
        print(unavailable ? "SUITE UNAVAILABLE: \(name) (WebKit can't be confined in tests; not run)" : skipped ? "SUITE SKIPPED: \(name) (exit 77, not run)" : status == 0 ? "SUITE PASS: \(name)" : "SUITE FAIL: \(name) (exit \(status))")
    }
    print("\nSuite summary:")
    for result in results { print("  \(result["skipped"] as? Bool == true ? "skipped" : result["exitCode"] as? Int32 == 0 ? "pass" : "FAIL") \(result["suite"]!) · exit \(result["exitCode"]!) · \(String(format: "%.1f", result["seconds"] as! Double))s") }
    let skippedSuites = results.filter { $0["skipped"] as? Bool == true }.compactMap { $0["suite"] as? String }
    let failed = results.filter { $0["exitCode"] as? Int32 != 0 && $0["skipped"] as? Bool != true }
    let skippedNote = skippedSuites.isEmpty ? "" : "; \(skippedSuites.count) skipped, not run: \(skippedSuites.joined(separator: ", "))"
    guard failed.isEmpty else { fputs("FAIL: \(failed.count) of \(results.count) native Swift suites failed: \(failed.compactMap { $0["suite"] as? String }.joined(separator: ", "))\(skippedNote)\n", stderr); exit(1) }
    // A skipped suite is not a pass: the whole run exits 77 so no caller reads it as green.
    guard skippedSuites.isEmpty else { print("SKIPPED: \(results.count - skippedSuites.count) of \(results.count) native Swift suites passed\(skippedNote)"); exit(skippedExit) }
    print("PASS: \(names.count) native Swift suites")
} catch { fputs("\(error.localizedDescription)\n",stderr); exit(1) }
