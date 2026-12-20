import AppKit
import Foundation
import SwiftUI
import Vision

// Pictures of About, License & Notices, the Help menu, the feedback sheet, and the header,
// for a beta channel and for Staging, in Midnight and Parchment. Every window is parked off
// screen. Nothing is sent. The clipboard used here is private to this process.

private final class AboutShotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main struct AboutFeedbackShotsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let environment = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: environment["SILKWIRE_SOURCE_CHECKOUT"] ?? FileManager.default.currentDirectoryPath, isDirectory: true)
        if let icon = NSImage(contentsOf: root.appendingPathComponent("Resources/Compiled/macOS/Silkwire.icns")) { NSApp.applicationIconImage = icon }
        let files = FileManager.default
        let keep = environment["SILKWIRE_ABOUT_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? root.appendingPathComponent("output/about-feedback-shots")
        try files.createDirectory(at: keep, withIntermediateDirectories: true)
        let mac = "Version 15.2 (Build 24C101)"
        let beta = BuildFacts(name: "Silkwire", channel: "Beta", version: "2026.12.11", build: "3", commit: "abc1234", macOS: mac)
        let staging = BuildFacts(name: "Silkwire", channel: "Staging", version: "2026.12.11", build: "3", commit: "abc1234", macOS: mac)
        let people = try ReleaseTeam.load(from: root.appendingPathComponent("Resources/About/team.json"))
        let notice = try String(contentsOf: root.appendingPathComponent("NOTICE"), encoding: .utf8)
        let license = try String(contentsOf: root.appendingPathComponent("LICENSE"), encoding: .utf8)
        let font = try String(contentsOf: root.appendingPathComponent("Resources/Assets/Fonts/OFL.txt"), encoding: .utf8)
        let documents = [
            BundledText(title: "Apache License 2.0", text: license),
            BundledText(title: "Notice", text: notice),
            BundledText(title: "Font license", text: font),
        ]
        let copyright = BundledNotices.copyrightLine(notice)
        let board = NSPasteboard(name: NSPasteboard.Name("silkwire-about-shots-" + UUID().uuidString))
        defer { board.releaseGlobally() }
        func write(_ facts: BuildFacts) { _ = FeedbackClipboard.write(facts, to: board) }

        func pump(_ seconds: Double = 0.2) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is AboutShotWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        func capture(_ view: NSView, _ name: String) -> [String] {
            view.layoutSubtreeIfNeeded(); view.display()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return [] }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return [] }
            let width = image.width, height = image.height
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return [] }
            var background = SilkwireTheme.windowNSColor.cgColor
            (view.window?.effectiveAppearance ?? view.effectiveAppearance).performAsCurrentDrawingAppearance {
                background = (view.window?.backgroundColor ?? SilkwireTheme.windowNSColor).usingColorSpace(.sRGB)?.cgColor ?? background
            }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let flat = context.makeImage(), let png = NSBitmapImageRep(cgImage: flat).representation(using: .png, properties: [:]) else { return [] }
            try? png.write(to: keep.appendingPathComponent(name + ".png"))
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: flat).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        }
        func shoot<V: View>(_ view: V, _ name: String, width: CGFloat, height: CGFloat?, appearance: NSAppearance?) -> [String] {
            let host = NSHostingView(rootView: AnyView(view))
            host.appearance = appearance
            let size = NSSize(width: width, height: height ?? 200)
            host.frame = NSRect(origin: .zero, size: size)
            let window = AboutShotWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.titlebarAppearsTransparent = true
            appearance?.performAsCurrentDrawingAppearance { window.backgroundColor = SilkwireTheme.windowNSColor }
            window.contentView = host
            window.orderFront(nil)
            for _ in 0..<3 { host.layoutSubtreeIfNeeded(); pump(0.15) }
            if height == nil {
                let fit = host.fittingSize
                window.setContentSize(NSSize(width: width, height: max(80, fit.height)))
                for _ in 0..<3 { host.layoutSubtreeIfNeeded(); pump(0.15) }
            }
            let text = capture(host, name) + spoken(host)
            window.orderOut(nil); window.contentView = nil; window.close(); pump(0.05)
            return text
        }
        func spoken(_ view: NSView) -> [String] {
            var found: [String] = []
            func walk(_ node: NSObject, _ depth: Int) {
                guard depth < 40 else { return }
                for key in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"] {
                    if node.responds(to: NSSelectorFromString(key)), let text = node.value(forKey: key) as? String, !text.isEmpty { found.append(text) }
                }
                let children = node.responds(to: NSSelectorFromString("accessibilityChildren")) ? node.value(forKey: "accessibilityChildren") as? [NSObject] : nil
                for child in children ?? [] { walk(child, depth + 1) }
            }
            walk(view, 0)
            return found
        }
        func has(_ text: [String], _ needle: String) -> Bool { text.contains { $0.localizedCaseInsensitiveContains(needle) } }

        let defaults = SilkwireDefaults.store
        let savedTheme = defaults.object(forKey: ThemeChoice.storageKey)
        defer { defaults.set(savedTheme, forKey: ThemeChoice.storageKey); NSApplication.shared.appearance = nil }
        let themes: [(name: String, choice: ThemeChoice, appearance: NSAppearance.Name)] = [("midnight", .midnight, .darkAqua), ("parchment", .parchment, .aqua)]
        for theme in themes {
            let appearance = NSAppearance(named: theme.appearance)
            defaults.set(theme.choice.rawValue, forKey: ThemeChoice.storageKey)
            NSApplication.shared.appearance = appearance
            pump(0.3)
            let t = theme.name
            let about = shoot(AboutSilkwireView(facts: beta, people: people, copyright: copyright, icon: NSApp.applicationIconImage, copy: { write(beta) }, openWebsite: {}, openSource: {}, openNotices: {}), "about-beta-\(t)", width: 420, height: nil, appearance: appearance)
            let aboutOK = has(about, "Silkwire") && has(about, "2026.12.11") && has(about, "abc1234") && has(about, "Copy Build") && has(about, "Jason") && (has(about, "pre-release") || has(about, "pre release") || has(about, "prerelease"))
            if !aboutOK { print("OCR about-beta-\(t): " + about.joined(separator: " | ")) }
            check(aboutOK, "\(t) About shows the beta line, the team and the pre-release note")
            check(!has(about, mac), "\(t) About does not put the macOS version on the visible line")
            let aboutStaging = shoot(AboutSilkwireView(facts: staging, people: people, copyright: copyright, icon: NSApp.applicationIconImage, copy: {}, openWebsite: {}, openSource: {}, openNotices: {}), "about-staging-\(t)", width: 420, height: nil, appearance: appearance)
            check(has(aboutStaging, "Staging") && !has(aboutStaging, "pre-release"), "\(t) Staging About names the channel and is not the beta note")
            let notices = shoot(NoticesView(documents: documents), "notices-\(t)", width: 560, height: 520, appearance: appearance)
            check(has(notices, "License") && has(notices, "Apache"), "\(t) License & Notices shows the license")
            let help = shoot(HelpMenuPicture(staging: false), "help-beta-\(t)", width: 240, height: nil, appearance: appearance)
            check(has(help, "Silkwire Help") && has(help, "Send Feedback") && has(help, "Silkwire Website") && !has(help, "Mark Blank"), "\(t) the beta Help menu adds feedback and the website, without Mark Blank Chat")
            let helpStaging = shoot(HelpMenuPicture(staging: true), "help-staging-\(t)", width: 240, height: nil, appearance: appearance)
            check(has(helpStaging, "Mark Blank"), "\(t) the Staging Help menu still has Mark Blank Chat")
            board.clearContents()
            let feedback = shoot(FeedbackSheet(facts: beta, write: { write(beta) }, openPage: {}), "feedback-\(t)", width: 480, height: nil, appearance: appearance)
            let feedbackOK = has(feedback, "Send Feedback") && has(feedback, "2026.12.11") && has(feedback, "abc1234") && (has(feedback, "clipboard") || has(feedback, "clip board") || has(feedback, "paste")) && (has(feedback, "Copy and Open") || has(feedback, "copy and open"))
            if !feedbackOK { print("OCR feedback-\(t): " + feedback.joined(separator: " | ")) }
            check(feedbackOK, "\(t) the feedback sheet shows the whole build line and says the button copies it")
            check(board.string(forType: .string) == nil, "\(t) opening the sheet does not copy the build line")
            let headerBeta = shoot(RoomHeaderLeading(betaFeedback: true, trustedStaging: false, openFeedback: {}, openStaging: {}).padding(16).frame(width: 360, height: 48, alignment: .leading), "header-beta-\(t)", width: 360, height: 48, appearance: appearance)
            check(has(headerBeta, "Beta Feedback") && !has(headerBeta, "Trusted Staging"), "\(t) the beta header has Beta Feedback")
            let headerStaging = shoot(RoomHeaderLeading(betaFeedback: false, trustedStaging: true, openFeedback: {}, openStaging: {}).padding(16).frame(width: 360, height: 48, alignment: .leading), "header-staging-\(t)", width: 360, height: 48, appearance: appearance)
            check(has(headerStaging, "Trusted Staging") && !has(headerStaging, "Beta Feedback"), "\(t) the Staging header keeps Trusted Staging and has no Beta Feedback")
            // Build 12: Silkwire Beta with standing access keeps its own "Private workspaces" control beside Beta Feedback.
            let savedEdition = TestEdition.selected
            TestEdition.selected = .beta
            let headerBetaTrusted = shoot(HStack(spacing: 12) { RoomHeaderLeading(betaFeedback: true, trustedStaging: true, openFeedback: {}, openStaging: {}) }.padding(16).frame(width: 360, height: 48, alignment: .leading), "header-beta-private-\(t)", width: 360, height: 48, appearance: appearance)
            TestEdition.selected = savedEdition
            let betaTrustedOK = has(headerBetaTrusted, "Beta Feedback") && has(headerBetaTrusted, "Private workspaces") && !has(headerBetaTrusted, "Staging")
            if !betaTrustedOK { print("OCR header-beta-private-\(t): " + headerBetaTrusted.joined(separator: " | ")) }
            check(betaTrustedOK, "\(t) Beta with private workspaces shows Beta Feedback and Private workspaces, and never Staging")
        }
        check(!beta.copyText.contains("conversation"), "the copied line has no conversation text")
        print("AboutFeedbackShotsTests: \(checks) checks, \(failures) failures")
        print("Pictures: " + keep.path)
        if failures > 0 { exit(1) }
    }
}
