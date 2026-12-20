import AppKit
import Foundation
import SwiftUI
import Vision

// Beta 14 onboarding polish (Jason's Dec 13 MacBook run): five numbered steps, one "Continue" from
// Connect, step 5 "Your project (optional)" ending in "Start chatting", detection that looks again
// when the app becomes active / on Add a teammate and Connect / before offering an install,
// "Connect <name>" once an app is found, the account links on one line, a legend drawn like the
// threads, and the folder drawn only once chosen.
//
// Drawn offscreen in the real setup window (960 x 640, the size setup always has) in Midnight,
// Parchment and Phosphor, read back with on-device OCR and pixels. Everything is synthetic: a fresh
// library in a temporary folder, fixture "apps" (plain files in the fixture's own folder that the
// scanner looks for), a fake sign-in tool and fake teammates. Nothing is installed, downloaded or
// signed in; no provider is contacted. SILKWIRE_ONBOARDING_FIVE_SHOTS=<folder> keeps the PNGs.

@MainActor fileprivate func offscreenRect(width: CGFloat, height: CGFloat) -> NSRect {
    let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
    return NSRect(x: union.minX - 14000, y: union.minY - 14000, width: width, height: height)
}

/// The fixture Mac: which apps are present (files) and which accounts are signed in.
@MainActor fileprivate enum Fixture {
    static var folder = URL(fileURLWithPath: "/nonexistent")
    static func app(_ provider: String) -> URL { folder.appendingPathComponent("Apps/\(provider)-fixture") }
    static func present(_ provider: String) -> Bool { FileManager.default.fileExists(atPath: app(provider).path) }
    static func add(_ provider: String) {
        try? FileManager.default.createDirectory(at: app(provider).deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: app(provider).path, contents: Data("fixture\n".utf8))
    }
    static func remove(_ provider: String) { try? FileManager.default.removeItem(at: app(provider)) }
    static var signedIn: Set<String> = ["codex"]
    static var sent = 0
}

@MainActor fileprivate final class FixtureTransport: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        guard Fixture.signedIn.contains(agent) else { throw nativeFailure("Not signed in on this fixture Mac.") }
        let value = saved ?? ProviderIdentity(id: "fixture-\(agent)-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { Fixture.sent += 1 }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {
        let status: ConnectorStatus = Fixture.signedIn.contains(agent) ? .confirmed : .signedOut
        return ConnectionDetail(agent: agent, installed: Fixture.present(agent), signedIn: status == .confirmed, account: status == .confirmed ? "fixture account" : "Not signed in",
                                model: "Provider default", effort: "Provider default", speed: "Provider default", permissions: "Not checked", usage: [], models: [], note: nil, accountStatus: status)
    }
}

@MainActor fileprivate final class FixtureSignIn: SetupSignInConnector {
    var provider: String?
    var starts: [String] = []
    func start(_ provider: String, progress: @escaping (String) -> Void, ended: @escaping (SetupSignInEnd) -> Void) -> (started: Bool, reason: String) {
        self.provider = provider; starts.append(provider)
        progress("Finish signing in in the browser window that opened.")
        return (true, "")
    }
    func cancel() { provider = nil }
}

fileprivate struct Word { let text: String; let rect: CGRect }
fileprivate struct Shot {
    let words: [Word]
    let pixels: [UInt8]
    let width: Int, height: Int, scale: CGFloat
    var text: String { words.map(\.text).joined(separator: " ") }
    /// Letters and digits only, lowercased: OCR line breaks and punctuation don't matter.
    func reads(_ phrase: String) -> Bool {
        func plain(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        return plain(text).contains(plain(phrase))
    }
    func word(_ part: String) -> Word? { words.first { $0.text.localizedCaseInsensitiveContains(part) } }
    /// RGB at a point (points from the top left).
    func rgb(_ x: CGFloat, _ y: CGFloat) -> (Int, Int, Int)? {
        let px = Int(x * scale), py = Int(y * scale)
        guard px >= 0, py >= 0, px < width, py < height else { return nil }
        let i = (py * width + px) * 4
        return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
    }
    /// The x (points) of every pixel in a rectangle within `tolerance` of a colour.
    func xs(_ color: (Int, Int, Int), in rect: CGRect, tolerance: Int = 36) -> [CGFloat] {
        var out: [CGFloat] = []
        var y = rect.minY
        while y < rect.maxY {
            var x = rect.minX
            while x < rect.maxX {
                if let c = rgb(x, y), abs(c.0 - color.0) <= tolerance, abs(c.1 - color.1) <= tolerance, abs(c.2 - color.2) <= tolerance { out.append(x) }
                x += 1 / scale
            }
            y += 1 / scale
        }
        return out
    }
    /// How many pixels in a rectangle (points) are within `tolerance` of a colour.
    func count(_ color: (Int, Int, Int), in rect: CGRect, tolerance: Int = 36) -> Int {
        var n = 0
        var y = rect.minY
        while y < rect.maxY {
            var x = rect.minX
            while x < rect.maxX {
                if let c = rgb(x, y), abs(c.0 - color.0) <= tolerance, abs(c.1 - color.1) <= tolerance, abs(c.2 - color.2) <= tolerance { n += 1 }
                x += 1 / scale
            }
            y += 1 / scale
        }
        return n
    }
}

@main struct OnboardingFiveStepsShotsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        var passed: [String] = [], failed: [String] = [], report: [String] = []
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { passed.append(label); print("PASS " + label) } else { failures += 1; failed.append(label); print("FAIL: " + label) }
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        func spin(_ n: Int = 3) { for _ in 0..<n { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) } }
        func wait(_ seconds: Double = 15, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            return condition()
        }
        let files = FileManager.default
        let keep = ProcessInfo.processInfo.environment["SILKWIRE_ONBOARDING_FIVE_SHOTS"]
        let shots = keep.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? SilkwireTemporary.directory.appendingPathComponent("onboarding-five-" + UUID().uuidString)
        try files.createDirectory(at: shots, withIntermediateDirectories: true)
        defer { if keep == nil { try? files.removeItem(at: shots) } }

        // MARK: Fixture library, fixture apps, fixture projects folder
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("onboarding-five-" + UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        let projects = base.appendingPathComponent("Home/Documents/Projects")
        for folder in [root, projects] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? files.removeItem(at: base) }
        Fixture.folder = base.appendingPathComponent("Fixture")
        func useLibrary(_ library: URL) {
            SetupModel.folderOverride = library.appendingPathComponent("Setup", isDirectory: true)
            AgentBriefing.folderOverride = library.appendingPathComponent("About You", isDirectory: true)
            UserIdentity.invalidate()
        }
        useLibrary(root)
        func open(_ library: URL) -> ConversationStore {
            let environment = WorkspaceEnvironment(staging: true, library: library)
            return ConversationStore(directory: library, transportFactory: { agent, _ in FixtureTransport(agent) }, environment: environment, workspaceSandbox: environment)
        }
        var store = open(root)
        check(store.storageError == nil, "fixture library opens")

        let signIn = FixtureSignIn()
        var installRequests = 0
        OnboardingView.testConnector = { signIn }
        OnboardingView.testInstalled = { Fixture.present($0) }
        OnboardingView.testInstaller = {
            ConnectorInstaller(fetch: { url, _ in installRequests += 1; return InstallScriptDownload(data: Data("#!/bin/sh\nexit 1\n".utf8), finalURL: url, status: 200) },
                               discover: { Fixture.present($0) ? Fixture.app($0).path : nil }, home: base, timeout: 5, refusal: { nil })
        }
        OnboardingView.testFolderBookmark = { selected in
            guard selected.path == ProjectLocation.normalizedPath(projects.path) else { throw nativeFailure("Unexpected non-fixture bookmark request") }
            return try selected.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        defer {
            OnboardingView.testConnector = nil; OnboardingView.testInstalled = nil; OnboardingView.testInstaller = nil
            OnboardingView.testFolderBookmark = nil; OnboardingView.testDriver = nil
            SetupModel.folderOverride = nil; AgentBriefing.folderOverride = nil
        }

        // MARK: The setup window
        var driver = OnboardingTestDriver()
        let window = NSWindow(contentRect: offscreenRect(width: 960, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        var host: NSHostingView<OnboardingView>?
        func mount(_ setup: SetupModel) {
            driver = OnboardingTestDriver(); OnboardingView.testDriver = driver
            let view = NSHostingView(rootView: OnboardingView(store: store, setup: setup))
            view.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
            window.contentView = view; host = view
            spin(6)
        }
        func unmount() { window.contentView = nil; host = nil; spin(3) }
        func reading() -> OnboardingTestDriver.Reading { driver.read!() }
        func activate() {
            // What macOS posts when the person switches back to Silkwire.
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            spin(4)
        }

        let themes: [ThemeChoice] = [.midnight, .parchment, .phosphor]
        func setTheme(_ theme: ThemeChoice) {
            SilkwireDefaults.store.set(theme.rawValue, forKey: ThemeChoice.storageKey)
            AppearanceFollow.shared.applySaved()
            window.appearance = NSAppearance(named: theme.appearanceName ?? .darkAqua)
            spin(5)
        }
        func capture(_ name: String, content: NSView? = nil) -> Shot {
            guard let view = content ?? host else { return Shot(words: [], pixels: [], width: 0, height: 0, scale: 1) }
            view.layoutSubtreeIfNeeded(); view.display()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return Shot(words: [], pixels: [], width: 0, height: 0, scale: 1) }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let drawn = rep.cgImage else { return Shot(words: [], pixels: [], width: 0, height: 0, scale: 1) }
            let w = drawn.width, h = drawn.height
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let image: CGImage? = bytes.withUnsafeMutableBytes { raw in
                guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                context.setFillColor(CGColor(gray: 0.5, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: w, height: h))
                context.draw(drawn, in: CGRect(x: 0, y: 0, width: w, height: h))
                return context.makeImage()
            }
            guard let image else { return Shot(words: [], pixels: [], width: 0, height: 0, scale: 1) }
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? png.write(to: shots.appendingPathComponent(name + ".png")) }
            let scale = CGFloat(w) / view.bounds.width
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let size = view.bounds.size
            let words = (request.results ?? []).compactMap { observation -> Word? in
                guard let text = observation.topCandidates(1).first?.string else { return nil }
                let box = observation.boundingBox
                return Word(text: text, rect: CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height, width: box.width * size.width, height: box.height * size.height))
            }
            return Shot(words: words, pixels: bytes, width: w, height: h, scale: scale)
        }
        /// The setup content's scroll view: how tall its content is against what fits on screen.
        func scrollFit() -> (content: CGFloat, visible: CGFloat)? {
            func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, scroll.frame.width > 400, scroll.frame.width < 700 { return scroll }
                for sub in view.subviews { if let found = find(sub) { return found } }
                return nil
            }
            guard let view = host, let scroll = find(view), let document = scroll.documentView else { return nil }
            return (document.frame.height, scroll.contentView.bounds.height)
        }
        /// The theme's resolved colour for a setup colour, as 0...255 sRGB.
        func rgb(_ color: Color, dark: Bool) -> (Int, Int, Int) {
            var out = (0, 0, 0)
            NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                let c = NSColor(color).usingColorSpace(.sRGB) ?? .black
                out = (Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
            }
            return out
        }
        let footerTop: CGFloat = 640 - 76 - 1

        func workspaceShots(_ label: String) {
            let frame = offscreenRect(width: 1120, height: 720)
            let workspace = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            workspace.isReleasedWhenClosed = false
            defer { workspace.contentView = nil; workspace.orderOut(nil); workspace.close() }
            for theme in [ThemeChoice.midnight, .parchment] {
                setTheme(theme)
                workspace.appearance = window.appearance
                let view = NSHostingView(rootView: ConversationView(store: store, notifications: CompletionNotifications()).frame(width: frame.width, height: frame.height))
                workspace.contentView = view
                workspace.orderBack(nil)
                spin(4)
                let shot = capture("\(label)-\(theme.rawValue)", content: view)
                print("Workspace OCR: " + shot.text.prefix(420))
                if label == "00-empty" {
                    check(shot.reads("Your rooms start here"), "\(theme.title) empty workspace shows 'Your rooms start here'")
                    check(!shot.reads("Get started"), "\(theme.title) empty workspace omits 'Get started'")
                    check(shot.text.localizedCaseInsensitiveContains("agents") && !["Claude", "Codex", "ChatGPT", "Grok", "Your teammate"].contains(where: shot.text.contains), "\(theme.title) empty headings, no teammate names")
                }
                workspace.contentView = nil
            }
        }

        for id in ["claude", "codex", "grok"] { Fixture.add(id) }
        check(store.sidebarTeam(store.activeProject!).isEmpty && store.participants.isEmpty && store.conversations.allSatisfy(store.isBootstrapRoom), "three installed apps yield zero teammates and rooms")
        workspaceShots("00-empty")
        for id in ["claude", "grok"] { Fixture.remove(id) }

        // MARK: (b) Cold launch with the fixture ChatGPT app already present
        Fixture.add("codex")
        let setup = SetupModel()
        mount(setup)
        check(wait { driver.read != nil }, "the setup window registered its controls")
        check(reading().eyebrow == "STEP 1 OF 5 · WELCOME", "welcome: STEP 1 OF 5 (\(reading().eyebrow))")
        for theme in [ThemeChoice.midnight, .parchment] {
            setTheme(theme)
            _ = capture("01-welcome-\(theme.rawValue)")
        }
        driver.primary!(); spin(8)   // let the step's slide-in finish before the picture
        setTheme(.midnight)
        let nameShot = capture("02-name-midnight")
        check(!nameShot.text.localizedCaseInsensitiveContains("About you"), "6 · name step: no About you mention (read: \(nameShot.text.prefix(400)))")
        check(nameShot.reads("model providers receive your name"), "6 · name step still says who receives the name")
        driver.setName!("Robin"); driver.primary!(); spin(8)
        check(reading().step == .team && reading().eyebrow == "STEP 3 OF 5 · ADD A TEAMMATE", "on step 3 of 5 (\(reading().eyebrow))")
        check(wait { reading().states[.chatGPT]?.isFound == true }, "2b · cold launch with the fixture app present: ChatGPT is found")
        check(reading().picks == [.chatGPT], "2b · and starts picked")

        // Step 3 pictures, found (no "Nothing was found" line), all three themes.
        var linksOneLine = true, fitFound = true
        for theme in themes {
            setTheme(theme)
            let shot = capture("03-team-found-\(theme.rawValue)")
            // The links row: "Don't have an account yet?" and the last-drawn "OpenRouter" (the link, below its card).
            let title = shot.word("have an account")
            let router = shot.words.filter { $0.text.contains("OpenRouter") }.max { $0.rect.midY < $1.rect.midY }
            let oneLine = title.map { t in t.text.contains("OpenRouter") || (router.map { abs($0.rect.midY - t.rect.midY) < 8 } ?? false) } ?? false
            linksOneLine = linksOneLine && oneLine
            print("\(theme.title) links row: title \(title.map { "\($0.text) @\(Int($0.rect.midY))" } ?? "none"), OpenRouter \(router.map { "\($0.text) @\(Int($0.rect.midY))" } ?? "none")")
            let bottom = [title, router].compactMap { $0?.rect.maxY }.max() ?? 9999
            fitFound = fitFound && bottom < footerTop
            check(!shot.text.contains("Nothing was found"), "\(theme.title) step 3: no 'Nothing was found' line while ChatGPT is found")
            print("\(theme.title) step 3 found: links bottom \(Int(bottom)) pt, footer line at \(Int(footerTop)) pt; read: \(shot.text.prefix(500))")
        }
        let fit1 = scrollFit()
        check(linksOneLine, "4 · 'Don't have an account yet?' and its four links share one line (all three themes)")
        // Item 4 asks for a report, not a change: what fits at setup's 640-pt height.
        report.append("found (no 'Nothing was found' line): four cards and the links row \(fitFound ? "show" : "do NOT all show") without scrolling; the setup column's content is \(fit1.map { Int($0.content) } ?? -1) pt for \(fit1.map { Int($0.visible) } ?? -1) pt visible")

        // MARK: (a) Remove and add fixture apps while the picker is open; switch away and back
        Fixture.remove("codex")
        spin(2)
        check(reading().states[.chatGPT]?.isFound == true, "2a · removed while open: unchanged until the app is active again (no polling)")
        activate()
        check(reading().states[.chatGPT] == .notFound && reading().step == .team, "2a · back in the app: ChatGPT now reads not found, still on step 3, no Exit setup round-trip")
        var fitNothing = true
        for theme in themes {
            setTheme(theme)
            let shot = capture("03-team-nothing-found-\(theme.rawValue)")
            let bottom = shot.word("have an account")?.rect.maxY ?? 9999   // not read at all: drawn below the fold
            fitNothing = fitNothing && bottom < footerTop
            check(shot.reads("Nothing was found on this Mac yet"), "\(theme.title) step 3: 'Nothing was found on this Mac yet' shows when nothing is found")
            print("\(theme.title) step 3 nothing found: links bottom \(Int(bottom)) pt, footer line at \(Int(footerTop)) pt")
        }
        let fit2 = scrollFit()
        report.append("with 'Nothing was found on this Mac yet': four cards \(fitNothing ? "and the links row show" : "show, but the links row is below the fold (scrolling needed)"); content \(fit2.map { Int($0.content) } ?? -1) pt for \(fit2.map { Int($0.visible) } ?? -1) pt visible")
        Fixture.add("codex"); Fixture.add("claude")
        activate()
        check(reading().states[.chatGPT]?.isFound == true && reading().states[.claude]?.isFound == true, "2a · added while away: both cards read found after switching back")
        Fixture.remove("claude"); activate()
        check(reading().states[.claude] == .notFound, "2a · removed again: Claude's card reads not found after switching back")
        driver.toggle!(.claude); spin()
        check(reading().picks == [.claude, .chatGPT], "picked Claude and ChatGPT")

        // MARK: Reaching Connect looks again
        Fixture.add("claude")   // installed while on step 3, no switch away
        driver.primary!(); spin(8)
        check(reading().step == .connect && reading().eyebrow == "STEP 4 OF 5 · CONNECT", "on step 4 of 5 (\(reading().eyebrow))")
        check(reading().states[.claude]?.isFound == true, "2 · reaching Connect looked again: Claude installed meanwhile is found")
        check(reading().primaryTitle == "Continue" && !reading().primaryEnabled, "Continue disabled until someone is ready")
        driver.toggle!(.grok)
        for theme in [ThemeChoice.midnight, .parchment] {
            setTheme(theme)
            _ = capture("04a-disabled-\(theme.rawValue)")
        }
        driver.toggle!(.grok)
        setTheme(.midnight)
        let connectFound = capture("04a-connect-found-midnight")
        check(connectFound.text.contains("Connect ChatGPT") && connectFound.text.contains("Connect Claude") && !connectFound.text.contains("Set up ChatGPT"), "3 · the cards read 'Connect ChatGPT' and 'Connect Claude' (read: \(connectFound.text.prefix(500)))")

        // MARK: Before offering to install, look again
        Fixture.remove("claude"); activate()
        check(reading().states[.claude] == .notFound && !reading().primaryEnabled, "not found again: Continue stays disabled")
        Fixture.add("claude")   // installed meanwhile, no switch away
        driver.setUp!(.claude); spin(6)
        check(window.attachedSheet == nil && installRequests == 0, "2 · Set up looked again first: Claude is here now, so no install offer and nothing fetched")
        check(wait { signIn.starts.contains("claude") || reading().states[.claude]?.isBusy == true }, "2 · it went on to Claude's own sign-in instead")
        driver.cancel!(.claude); spin(4)
        check(wait { reading().states[.claude]?.isBusy == false && !store.connectionsLoading }, "Claude's sign-in cancelled; nothing added")
        setTheme(.midnight)
        let cancelled = capture("04c-claude-cancelled-midnight")
        check(cancelled.text.contains("Connect Claude") && !cancelled.text.contains("Set up Claude"), "3 · after a sign-in that didn't finish, Claude's app is still here: 'Connect Claude', not 'Set up'")

        // MARK: Connect ChatGPT (already signed in on the fixture) → one Continue
        driver.setUp!(.chatGPT)
        check(wait(20) { reading().states[.chatGPT]?.isReady == true && !store.connectionsLoading }, "ChatGPT connects (fixture account already signed in)")
        spin(4)
        check(reading().primaryTitle == "Continue" && reading().primaryEnabled && reading().secondaryTitles == ["Back"], "1 · ready: one purple Continue, no 'Continue setup' (\(reading().primaryTitle), \(reading().secondaryTitles))")
        var legendOK = true
        for theme in themes {
            setTheme(theme)
            let shot = capture("04b-connect-ready-\(theme.rawValue)")
            check(shot.text.contains("Continue") && !shot.text.contains("Continue setup"), "\(theme.title) step 4: Continue shows, 'Continue setup' doesn't")
            let dark = theme != .parchment
            let green = rgb(SetupColors.success, dark: dark), teal = rgb(SetupColors.pending, dark: dark)
            // The legend row in the right pane (OCR may read it as one line): green sample first, then teal.
            if let legend = shot.words.first(where: { $0.rect.minX > 582 && $0.text.contains("setup pending") }) {
                let row = CGRect(x: 584, y: legend.rect.midY - 4, width: 374, height: 8)
                // Parchment's green and teal are close: a tight tolerance keeps them apart.
                let gx = shot.xs(green, in: row, tolerance: 12), tx = shot.xs(teal, in: row, tolerance: 12)
                let gMean = gx.isEmpty ? 0 : gx.reduce(0, +) / CGFloat(gx.count), tMean = tx.isEmpty ? 0 : tx.reduce(0, +) / CGFloat(tx.count)
                print("\(theme.title) legend: \(gx.count) green px around x \(Int(gMean)), \(tx.count) teal px around x \(Int(tMean)) (Ready is drawn first)")
                legendOK = legendOK && gx.count >= 40 && tx.count >= 15 && gMean < tMean
            } else { legendOK = false; print("\(theme.title) legend not found in: \(shot.text.prefix(400))") }
        }
        check(legendOK, "5 · legend: the Ready sample is green solid and the pending sample teal dashed, the threads' own colours (all three themes)")

        driver.toggle!(.grok)
        check(reading().reason == "1 of 3 connected. You can connect the others later.", "one of three progress")
        for theme in [ThemeChoice.midnight, .parchment] {
            setTheme(theme)
            _ = capture("04d-partial-\(theme.rawValue)")
        }

        // MARK: Step 5
        driver.primary!(); spin(8)
        check(!reading().caption.contains("Claude") && !reading().caption.contains("Grok") && reading().caption.contains("ChatGPT"), "only ready teammates in project preview")
        check(reading().step == .project && reading().eyebrow == "STEP 5 OF 5 · YOUR PROJECT (OPTIONAL)" && reading().primaryTitle == "Start chatting" && reading().primaryEnabled,
              "1 · step 5 of 5 · Your project (optional), ending in 'Start chatting' (\(reading().eyebrow) / \(reading().primaryTitle))")
        for theme in themes {
            setTheme(theme)
            let shot = capture("05a-project-no-folder-\(theme.rawValue)")
            let pane = CGRect(x: 582, y: 0, width: 378, height: 640)
            let folderBlue = shot.count(rgb(SetupColors.folder, dark: theme != .parchment), in: pane, tolerance: 20)
            check(!shot.text.contains("Projects folder:") && folderBlue < 6, "\(theme.title) step 5: no folder drawn until one is chosen (folder-blue px \(folderBlue))")
            check(shot.reads("Start chatting") && shot.reads("STEP 5 OF 5"), "\(theme.title) step 5: 'STEP 5 OF 5' and 'Start chatting' on screen")
        }

        // MARK: Quit and reopen during step 5
        unmount()
        store.shutdown(); spin(3)
        func relaunch(_ name: String) throws -> URL {
            let copy = base.appendingPathComponent(name, isDirectory: true)
            try files.copyItem(at: root, to: copy)
            try? files.removeItem(at: copy.appendingPathComponent(".conversation.lock"))
            return copy
        }
        let skipLibrary = try relaunch("Relaunch-skip"), folderLibrary = try relaunch("Relaunch-folder")

        useLibrary(skipLibrary)
        store = open(skipLibrary)
        let skipSetup = SetupModel()
        mount(skipSetup)
        check(wait { driver.read != nil } && reading().step == .project && reading().eyebrow.hasSuffix("STEP 5 OF 5 · YOUR PROJECT (OPTIONAL)"), "quit and reopen during step 5 resumes at step 5 (\(reading().eyebrow))")
        store.refreshConnections()
        check(wait(20) { reading().states[.chatGPT]?.isReady == true && !store.connectionsLoading }, "after the relaunch, ChatGPT reads ready again once its account check lands")
        check(reading().primaryTitle == "Start chatting" && reading().primaryEnabled, "reopened step 5: Start chatting")
        // Skip step 5: Start chatting with nothing filled in.
        Fixture.sent = 0
        driver.primary!()
        check(wait { skipSetup.state.completed }, "skipping step 5: setup completes")
        unmount()
        let project = store.activeProject
        check(store.conversation.focusedAgent == "codex" && store.targets == ["codex"], "skipping step 5 opens a chat with ChatGPT")
        check(store.preferences.projectsHome == nil && project?.connectedFolders.isEmpty == true && project?.destination == nil && skipSetup.state.projectsHomeReadGrant == nil,
              "skipping step 5: no Projects folder, no project folder, no read grant")
        check(store.conversation.messages.isEmpty && Fixture.sent == 0, "skipping step 5: nothing sent")
        store.shutdown(); spin(2)

        // MARK: Step 5 with a folder chosen (the other relaunch copy)
        useLibrary(folderLibrary)
        store = open(folderLibrary)
        mount(SetupModel())
        check(wait { driver.read != nil } && reading().step == .project, "second relaunch: step 5 again")
        store.refreshConnections()
        _ = wait(20) { reading().states[.chatGPT]?.isReady == true && !store.connectionsLoading }
        driver.useFolder!(projects); spin(4)
        check(reading().selectedFolder?.lastPathComponent == "Projects", "fixture Projects folder chosen (\(reading().problem ?? "no problem"))")
        var folderLine = true
        for theme in themes {
            setTheme(theme)
            let shot = capture("05b-project-folder-\(theme.rawValue)")
            let green = rgb(SetupColors.success, dark: theme != .parchment)
            // The folder's label sits 32 pt under the folder; the thread runs straight up from it.
            if let label = shot.words.last(where: { $0.text == "Projects" && $0.rect.minX > 582 }) {
                let folderY = label.rect.midY - 32
                let thread = CGRect(x: label.rect.midX - 3, y: folderY - 100, width: 6, height: 76)
                let n = shot.count(green, in: thread)
                print("\(theme.title) folder thread: green px \(n) between you and the folder")
                folderLine = folderLine && n >= 60
                check(shot.text.contains("Projects folder: Projects"), "\(theme.title) step 5: the caption names the chosen folder")
            } else { folderLine = false; print("\(theme.title) folder label not found: \(shot.text.prefix(400))") }
        }
        check(folderLine, "5 · a chosen folder is joined by a solid green line like a ready teammate (all three themes)")
        driver.setProjectName!("Field Notes")
        driver.primary!()
        spin(6)
        check(store.activeProject?.destination?.available == true && store.activeProject?.connectedFolders.isEmpty == true && Fixture.sent == 0, "Step 5 made an available destination without a folder grant or a send: \(reading().problem ?? "no error")")
        unmount()
        workspaceShots("06-first-room")
        store.shutdown()
        let sample = base.appendingPathComponent("Three")
        try files.createDirectory(at: sample, withIntermediateDirectories: true)
        useLibrary(sample)
        store = open(sample)
        check(store.addTeammates(["claude", "codex", "grok"]) && store.sidebarTeam(store.activeProject!).count == 3, "three explicit additions show up before a first room exists")
        workspaceShots("07-added")
        store.shutdown()
        window.orderOut(nil)

        print("\nREPORT (item 4, picker at setup's 640-pt height):\n" + report.map { "  - " + $0 }.joined(separator: "\n"))
        print("\nPASSED:\n" + passed.map { "  - " + $0 }.joined(separator: "\n"))
        print("FAILED:\n" + (failed.isEmpty ? "  (none)" : failed.map { "  - " + $0 }.joined(separator: "\n")))
        print("Screenshots: " + shots.path)
        print("\nOnboardingFiveStepsShotsTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
