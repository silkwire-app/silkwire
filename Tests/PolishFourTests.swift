import AppKit
import Foundation
import SwiftUI
import Vision

// Polish 4 (Jason, Dec 1). Synthetic library and fake teammates only; no provider is contacted and
// nothing is read from a real library. Every window is parked off screen by AgentTestOffscreen and
// drawn from its own views (nothing on the real screen is captured).
//   1  Avatars: TeammateLogoAvatar everywhere (company mark as the whole avatar, no corner badge);
//      the letter only when there's no mark and no picture of the teammate's own.
//   2  Custom avatars: per teammate (Hedy's never changes Eve's), in this library on this Mac,
//      never in anything sent to a teammate.
//   3  Chat: the name only. No model on the name line and no "Selected… Ran…" line; the receipt
//      stays stored and the model shows only on Teammates ("Last reply").
//   4  Hover actions: Copy and Share only; Send to Builder in the right-click menu; no Share to Today.
//   5  Sidebar: no L-bracket connectors. Settings: every page draws its title above its content.
//   6  A fixed clock: the minute counts come from \.silkwireFixedNow when it's set.
// SILKWIRE_POLISH_TEST_SHOTS=<folder> keeps the pictures the checks read.

@MainActor private final class PolishFourTransport: NativeAgentTransport {
    struct Request: Codable { let text: String; let requestID: String; let attachments: [Attachment]; let capabilities: String }
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var requests: [Request] = []
    static let report = "Selected: fixture-claude-model. Ran: fixture-claude-model · Fast"
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-polish4-teammate")
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        requests.append(Request(text: text, requestID: requestID, attachments: attachments, capabilities: capabilities))
        eventHandler?(.delta("The booking form keeps the member's slot while they confirm."))
        eventHandler?(.finished(status: "completed", message: Self.report))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fake teammate only") }
}

private final class PolishFourWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct Line { let text: String; let box: CGRect }

@main struct PolishFourTests {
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
        let files = FileManager.default
        let keep = environment["SILKWIRE_POLISH_TEST_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let keep { try files.createDirectory(at: keep, withIntermediateDirectories: true) }
        let checkout = URL(fileURLWithPath: environment["SILKWIRE_SOURCE_CHECKOUT"] ?? files.currentDirectoryPath, isDirectory: true)
        func source(_ file: String) -> String { (try? String(contentsOf: checkout.appendingPathComponent("Sources/Silkwire/" + file), encoding: .utf8)) ?? "" }
        /// The text between two markers (both must exist).
        func between(_ text: String, _ from: String, _ to: String) -> String? {
            guard let a = text.range(of: from), let b = text.range(of: to, range: a.upperBound..<text.endIndex) else { return nil }
            return String(text[a.lowerBound..<b.lowerBound])
        }

        // Synthetic library inside this suite's synthetic root.
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("PolishFour-" + UUID().uuidString)
        let library = base.appendingPathComponent("Library")
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        AgentBriefing.folderOverride = library.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = library.appendingPathComponent("Setup", isDirectory: true)
        SetupModel.shared.reload()
        var profile = UserProfile(); profile.preferredName = "Robin"; profile.shareIntroduction = true
        try AgentBriefing.save(profile)
        TeammateAvatarPictures.folderOverride = library.appendingPathComponent("Teammate Avatars", isDirectory: true)
        TeammateAvatarPictures.shared.forgetCache()

        func pump(_ seconds: Double = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
        }
        func settle(_ host: NSView) { for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.2) } }
        func host<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name = .darkAqua) -> (PolishFourWindow, NSHostingView<V>) {
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: appearance)
            host.frame = NSRect(origin: .zero, size: size)
            let window = PolishFourWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: appearance)
            window.backgroundColor = SilkwireTheme.windowNSColor
            window.contentView = host
            window.orderFront(nil) // parked off every screen by AgentTestOffscreen
            settle(host)
            return (window, host)
        }
        func unmount(_ window: NSWindow) { window.orderOut(nil); window.contentView = nil; window.close(); pump(0.15) }
        func bitmap(_ host: NSView) -> NSBitmapImageRep? {
            host.layoutSubtreeIfNeeded(); host.display()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let image = rep.cgImage, let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                                                   space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return rep }
            var background = NSColor.windowBackgroundColor.cgColor
            (host.window?.effectiveAppearance ?? host.effectiveAppearance).performAsCurrentDrawingAppearance {
                background = (host.window?.backgroundColor ?? .windowBackgroundColor).usingColorSpace(.sRGB)?.cgColor ?? background
            }
            context.setFillColor(background); context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return context.makeImage().map { NSBitmapImageRep(cgImage: $0) } ?? rep
        }
        func save(_ rep: NSBitmapImageRep?, _ name: String) {
            guard let keep, let png = rep?.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: keep.appendingPathComponent(name + ".png"))
        }
        func read(_ rep: NSBitmapImageRep?, host: NSView, in rect: CGRect? = nil) -> [Line] {
            guard let rep, let image = rep.cgImage else { return [] }
            let scale = CGFloat(image.width) / host.bounds.width
            let area = (rect ?? host.bounds).intersection(host.bounds)
            guard let piece = image.cropping(to: CGRect(x: area.minX * scale, y: area.minY * scale, width: area.width * scale, height: area.height * scale)) else { return [] }
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: piece).perform([request])
            return (request.results ?? []).compactMap { result in
                guard let text = result.topCandidates(1).first?.string else { return nil }
                let b = result.boundingBox
                return Line(text: text, box: CGRect(x: area.minX + b.minX * area.width, y: area.minY + (1 - b.maxY) * area.height, width: b.width * area.width, height: b.height * area.height))
            }
        }
        /// True when a and b are equal or differ by one inserted, removed or changed letter.
        func oneEditAway(_ a: String, _ b: String) -> Bool {
            let x = Array(a), y = Array(b)
            if x == y { return true }
            guard abs(x.count - y.count) <= 1 else { return false }
            var i = 0, j = 0, edits = 0
            while i < x.count && j < y.count {
                if x[i] == y[j] { i += 1; j += 1; continue }
                edits += 1; if edits > 1 { return false }
                if x.count > y.count { i += 1 } else if x.count < y.count { j += 1 } else { i += 1; j += 1 }
            }
            return edits + (x.count - i) + (y.count - j) <= 1
        }
        func has(_ lines: [Line], _ text: String) -> Bool { lines.contains { $0.text.localizedCaseInsensitiveContains(text) } }
        /// The avatar alone, as pixels (RGBA bytes), in one appearance.
        func pixels<V: View>(_ view: V, _ size: CGFloat = 40, appearance: NSAppearance.Name = .darkAqua) -> (bytes: Data, rep: NSBitmapImageRep?) {
            let (window, view) = host(view.frame(width: size, height: size), size: NSSize(width: size, height: size), appearance: appearance)
            let rep = bitmap(view)
            unmount(window)
            guard let image = rep?.cgImage, let data = image.dataProvider?.data else { return (Data(), rep) }
            return (data as Data, rep)
        }
        func centre(_ rep: NSBitmapImageRep?) -> (r: Int, g: Int, b: Int)? {
            guard let rep, let color = rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { return nil }
            return (Int(color.redComponent * 255), Int(color.greenComponent * 255), Int(color.blueComponent * 255))
        }
        /// A real synthetic PNG of one flat color (no personal picture is ever read).
        func flatPicture(_ name: String, red: CGFloat, green: CGFloat, blue: CGFloat) throws -> URL {
            // Drawn with Core Graphics: NSBitmapImageRep.setColor leaves every pixel empty inside the
            // sealed sandbox ("Unrecognized colorspace number -1"), which made a blank picture.
            guard let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw nativeFailure("no drawing context for \(name)") }
            context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            guard let image = context.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw nativeFailure("no PNG for \(name)") }
            let url = base.appendingPathComponent(name + ".png")
            try png.write(to: url)
            return url
        }

        let pictures = TeammateAvatarPictures.shared
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://hedy.synthetic.invalid/")

        // MARK: 1. One avatar everywhere, no corner badge
        print("== 1. Avatars")
        let all = (try? files.contentsOfDirectory(at: checkout.appendingPathComponent("Sources/Silkwire"), includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "swift" }.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n") ?? ""
        check(!all.isEmpty, "the app's sources are readable from the checkout")
        check(!all.contains("MarkedTeammateAvatar") && !all.contains("struct ProviderMark") && !all.contains("ProviderMark("), "no corner-badge avatar (MarkedTeammateAvatar, ProviderMark) is left in the app")
        check(!(between(source("SettingsKit.swift"), "struct TeammateAvatar: View", "\n}\n") ?? "badge").contains("badge"), "the letter avatar has no badge of any kind")
        let app = source("SilkwireApp.swift")
        check(between(app, "@ViewBuilder private var messageAvatar", "private var standardBody")?.contains("TeammateLogoAvatar(agent: agent") == true, "chat: a teammate's message uses TeammateLogoAvatar")
        check(between(source("SidebarRoomStatus.swift"), "struct SidebarParticipantRow", "private var connectionMenu")?.contains("TeammateLogoAvatar(agent: agent") == true, "sidebar: each teammate row uses TeammateLogoAvatar")
        check(source("TeamPanel.swift").components(separatedBy: "TeammateLogoAvatar(agent:").count - 1 == 2, "Team panel: list and header use TeammateLogoAvatar")
        check(source("ConnectionsView.swift").contains("TeammateLogoAvatar(agent: agent, name: name, size: 38)"), "Teammates overview rows use TeammateLogoAvatar")
        check(between(source("TeammatePage.swift"), "private var header: some View", "// MARK: Account")?.contains("TeammateLogoAvatar(agent: agent, name: name, size: 62)") == true, "a teammate's Teammates page uses TeammateLogoAvatar")
        check(between(source("OnboardingKit.swift"), "struct SetupLogo: View", "/// A calm status badge")?.contains("TeammateLogoAvatar(agent: teammate.id") == true, "onboarding uses TeammateLogoAvatar")
        check(between(source("WorkspaceChrome.swift"), "struct InitialCircle: View", "private var letter")?.contains("TeammateLogoAvatar(agent: agent") == true, "any other face for a teammate's name (room header, share picker) is TeammateLogoAvatar")

        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let mode = appearance == .darkAqua ? "dark" : "light"
            for (agent, name) in [("claude", "Claude"), ("codex", "Codex"), ("eve", "Eve"), ("grok", "Grok"), (hedy.agent, "Hedy")] {
                let logo = pixels(TeammateLogoAvatar(agent: agent, name: name), appearance: appearance)
                let letter = pixels(TeammateAvatar(name: name), appearance: appearance)
                save(logo.rep, "avatar-\(name.lowercased())-\(mode)")
                check(!logo.bytes.isEmpty && logo.bytes != letter.bytes, "\(mode) \(name): the company mark is the avatar, not the letter")
            }
            let none = pixels(TeammateLogoAvatar(agent: "fixture-nomark", name: "Zed"), appearance: appearance)
            let zed = pixels(TeammateAvatar(name: "Zed"), appearance: appearance)
            check(!none.bytes.isEmpty && none.bytes == zed.bytes, "\(mode): a teammate with no mark and no picture gets the letter avatar")
        }
        check(TeammateLogo.forAgent(hedy.agent) == .openClaw && TeammateLogo.forAgent("eve") == .openClaw, "Hedy and Eve both show the OpenClaw mark by default")

        // MARK: 2. Custom avatars, per teammate, local only
        print("== 2. Custom avatars")
        if let root = environment[TestIsolation.rootVariable] {
            let folder = TeammateAvatarPictures.folder.resolvingSymlinksInPath().path
            check(folder.hasPrefix(URL(fileURLWithPath: root).resolvingSymlinksInPath().path), "pictures are kept inside this run's synthetic library (\(folder))")
        } else { check(false, "the synthetic root is named") }
        let savedFolder = TeammateAvatarPictures.folderOverride
        TeammateAvatarPictures.folderOverride = nil
        check(TeammateAvatarPictures.folder == WorkspaceEnvironment.current.library.appendingPathComponent("Teammate Avatars", isDirectory: true), "in the app the folder is \"Teammate Avatars\" in the app's own library")
        TeammateAvatarPictures.folderOverride = savedFolder
        check(TeammateAvatarPictures.url("claude")?.lastPathComponent == "claude.png" && TeammateAvatarPictures.url(hedy.agent)?.lastPathComponent == hedy.agent + ".png", "one file per teammate, named by seat ID")
        check(["", "../eve", "Eve", "eve/../claude", "a.b", "remote-x y", String(repeating: "a", count: 65)].allSatisfy { TeammateAvatarPictures.url($0) == nil }, "a name that isn't a plain seat ID can't name a file")
        let eveBefore = pixels(TeammateLogoAvatar(agent: "eve", name: "Eve"))
        let hedyBefore = pixels(TeammateLogoAvatar(agent: hedy.agent, name: "Hedy"))
        let green = try flatPicture("synthetic-green", red: 0.05, green: 0.75, blue: 0.2)
        try pictures.change(hedy.agent, from: green)
        check(files.fileExists(atPath: TeammateAvatarPictures.url(hedy.agent)!.path) && !files.fileExists(atPath: TeammateAvatarPictures.url("eve")!.path), "Change avatar for Hedy writes Hedy's file only")
        let hedyAfter = pixels(TeammateLogoAvatar(agent: hedy.agent, name: "Hedy"))
        save(hedyAfter.rep, "avatar-hedy-custom")
        let c = centre(hedyAfter.rep)
        check(c.map { $0.g > 150 && $0.r < 60 && $0.b < 90 } == true, "Hedy's avatar is now her picture (centre \(c.map { "\($0)" } ?? "none"))")
        check(pixels(TeammateLogoAvatar(agent: "eve", name: "Eve")).bytes == eveBefore.bytes, "changing Hedy's avatar never changes Eve's")
        let orange = try flatPicture("synthetic-orange", red: 0.95, green: 0.55, blue: 0.1)
        try pictures.change("eve", from: orange)
        check(centre(pixels(TeammateLogoAvatar(agent: "eve", name: "Eve")).rep).map { $0.r > 200 && $0.b < 60 } == true && centre(pixels(TeammateLogoAvatar(agent: hedy.agent, name: "Hedy")).rep).map { $0.g > 150 && $0.r < 60 } == true,
              "Eve gets her own picture; Hedy keeps hers")
        try pictures.reset(hedy.agent)
        check(!files.fileExists(atPath: TeammateAvatarPictures.url(hedy.agent)!.path) && files.fileExists(atPath: TeammateAvatarPictures.url("eve")!.path), "Reset for Hedy removes Hedy's file only")
        check(pixels(TeammateLogoAvatar(agent: hedy.agent, name: "Hedy")).bytes == hedyBefore.bytes, "after Reset, Hedy shows the OpenClaw mark again")
        pictures.forgetCache()
        check(centre(pixels(TeammateLogoAvatar(agent: "eve", name: "Eve")).rep).map { $0.r > 200 } == true, "Eve's picture is read back from her file (kept after a fresh read)")

        // MARK: 2b. Reset removes only Silkwire's stored file (Reset avatar fix)
        // Every file here is synthetic and inside this run's synthetic root. Each refusal must throw the
        // exact refusal text and leave every file, folder, link and target as it was.
        print("== 2b. Reset: one plain file, nothing else")
        func kind(_ url: URL) -> FileAttributeType? { (try? files.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType } // never follows the last link
        func bytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }
        func refused(_ agent: String, _ text: String) -> Bool {
            do { try pictures.reset(agent); return false } catch { return error.localizedDescription == text }
        }
        let greenBytes = bytes(green)
        let eveFile = TeammateAvatarPictures.url("eve")!
        let eveBytes = bytes(eveFile)
        try pictures.change(hedy.agent, from: green)
        check(kind(TeammateAvatarPictures.url(hedy.agent)!) == .typeRegular, "Hedy has a stored picture again before the normal Reset")
        try pictures.reset(hedy.agent)
        check(kind(TeammateAvatarPictures.url(hedy.agent)!) == nil && pixels(TeammateLogoAvatar(agent: hedy.agent, name: "Hedy")).bytes == hedyBefore.bytes,
              "normal Reset removes Hedy's stored picture and her default avatar comes back")
        check(greenBytes != nil && bytes(green) == greenBytes, "the original photo Hedy's avatar was made from is untouched by Change and Reset")
        check(eveBytes != nil && bytes(eveFile) == eveBytes && kind(eveFile) == .typeRegular, "another teammate's avatar (Eve's) is untouched by Hedy's Reset")
        check((try? pictures.reset(hedy.agent)) != nil, "Reset with nothing stored is not an error")

        let hazard = "fixture-reset"
        let hazardURL = TeammateAvatarPictures.url(hazard)!
        // A folder where the picture would be.
        let inside = hazardURL.appendingPathComponent("inside.txt")
        let insideBytes = Data("synthetic folder content".utf8)
        try files.createDirectory(at: hazardURL, withIntermediateDirectories: true)
        try insideBytes.write(to: inside)
        check(refused(hazard, TeammateAvatarPictures.resetRefusedEntry), "a folder at the stored path: Reset refuses")
        check(kind(hazardURL) == .typeDirectory && bytes(inside) == insideBytes && (try? files.contentsOfDirectory(atPath: hazardURL.path)) == ["inside.txt"],
              "the folder and its contents are untouched")
        try? files.removeItem(at: hazardURL) // test cleanup of its own synthetic folder
        // A link to a picture outside the folder (a stand-in for the original photo).
        let target = base.appendingPathComponent("synthetic-link-target.png")
        try files.copyItem(at: green, to: target)
        try files.createSymbolicLink(at: hazardURL, withDestinationURL: target)
        check(refused(hazard, TeammateAvatarPictures.resetRefusedEntry), "a link at the stored path to a picture: Reset refuses")
        check(kind(hazardURL) == .typeSymbolicLink && (try? files.destinationOfSymbolicLink(atPath: hazardURL.path)) == target.path && bytes(target) == greenBytes,
              "the link and the picture it points to are untouched")
        try? files.removeItem(at: hazardURL)
        // A link to another teammate's avatar.
        try files.createSymbolicLink(at: hazardURL, withDestinationURL: eveFile)
        check(refused(hazard, TeammateAvatarPictures.resetRefusedEntry), "a link at the stored path to Eve's avatar: Reset refuses")
        check(kind(hazardURL) == .typeSymbolicLink && bytes(eveFile) == eveBytes && kind(eveFile) == .typeRegular, "the link and Eve's avatar are untouched")
        try? files.removeItem(at: hazardURL)
        // A link to a folder with something in it.
        let targetFolder = base.appendingPathComponent("synthetic-link-folder", isDirectory: true)
        let targetInside = targetFolder.appendingPathComponent("kept.txt")
        try files.createDirectory(at: targetFolder, withIntermediateDirectories: true)
        try insideBytes.write(to: targetInside)
        try files.createSymbolicLink(at: hazardURL, withDestinationURL: targetFolder)
        check(refused(hazard, TeammateAvatarPictures.resetRefusedEntry), "a link at the stored path to a folder: Reset refuses")
        check(kind(hazardURL) == .typeSymbolicLink && kind(targetFolder) == .typeDirectory && bytes(targetInside) == insideBytes
              && (try? files.contentsOfDirectory(atPath: targetFolder.path)) == ["kept.txt"], "the link, the folder it points to and its contents are untouched")
        try? files.removeItem(at: hazardURL)
        // A stored file that is a second name for another file (a hard link to a synthetic original photo):
        // it is a plain file, so Reset removes Silkwire's name only and the other name keeps its picture.
        let original = base.appendingPathComponent("synthetic-original-photo.png")
        try files.copyItem(at: green, to: original)
        try files.linkItem(at: original, to: hazardURL)
        check((try? pictures.reset(hazard)) != nil && kind(hazardURL) == nil, "a stored file sharing its data with another name: Reset removes Silkwire's name")
        check(bytes(original) == greenBytes && kind(original) == .typeRegular, "the other name (the original photo) keeps its picture")
        // The avatar folder itself redirected: "Teammate Avatars" is a link to a folder elsewhere.
        let elsewhere = base.appendingPathComponent("synthetic-elsewhere", isDirectory: true)
        let elsewherePicture = elsewhere.appendingPathComponent("claude.png")
        try files.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try files.copyItem(at: green, to: elsewherePicture)
        let redirected = library.appendingPathComponent("Redirected Avatars", isDirectory: true)
        try files.createSymbolicLink(at: redirected, withDestinationURL: elsewhere)
        TeammateAvatarPictures.folderOverride = redirected
        pictures.forgetCache()
        check(pictures.picture("claude") != nil, "positive control: the picture in the redirected folder is readable through the link")
        check(refused("claude", TeammateAvatarPictures.resetRefusedFolder), "a redirected avatar folder: Reset refuses")
        check(kind(redirected) == .typeSymbolicLink && bytes(elsewherePicture) == greenBytes && (try? files.contentsOfDirectory(atPath: elsewhere.path)) == ["claude.png"],
              "the link, the folder it points to and the picture in it are untouched")
        TeammateAvatarPictures.folderOverride = savedFolder
        pictures.forgetCache()
        check(kind(TeammateAvatarPictures.url(hazard)!) == nil && bytes(eveFile) == eveBytes, "back in the real avatar folder: no leftovers, Eve's avatar unchanged")
        // Code lines only: the doc comment names the flag it doesn't use.
        let pictureSource = source("TeammateAvatarPicture.swift").split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        check(!pictureSource.contains("removeItem") && !pictureSource.contains("AT_REMOVEDIR") && pictureSource.contains("unlinkat(folder, name, 0)")
              && pictureSource.contains("O_NOFOLLOW") && pictureSource.contains("AT_SYMLINK_NOFOLLOW"), "Reset removes one name with unlinkat: no removeItem, never a recursive delete")
        check(TeammateAvatarPictures.resetRefusedFolder == "Silkwire couldn't reset this avatar because its folder has been moved or linked elsewhere. Nothing was removed."
              && TeammateAvatarPictures.resetRefusedEntry == "Silkwire couldn't safely remove the saved avatar. Nothing was removed.",
              "Reset's two refusal messages are Jason's exact words (Dec 2)")
        check(source("TeammatePage.swift").contains("try pictures.reset(agent); avatarProblem = nil } catch { avatarProblem = error.localizedDescription }"),
              "the Teammates page shows why Reset left an avatar alone")
        let page = between(source("TeammatePage.swift"), "private var avatarControls", "// MARK: Account") ?? ""
        check(page.contains("Button(\"Change avatar…\")") && page.contains("pictures.change(agent, from: url)") && page.contains("Button(\"Reset\")") && page.contains("pictures.reset(agent)"),
              "each teammate's Teammates page has Change avatar… and Reset for that teammate only")
        check(page.contains("Only on this Mac. Never sent."), "the page says the picture stays on this Mac")

        // Live store with a fake teammate: pictures for Claude and Eve, then a message is sent.
        let claudePicture = try flatPicture("synthetic-blue", red: 0.1, green: 0.3, blue: 0.9)
        try pictures.change("claude", from: claudePicture)
        let savedBytes = try ["claude", "eve"].map { try Data(contentsOf: TeammateAvatarPictures.url($0)!) }
        let sourceBytes = try [claudePicture, orange].map { try Data(contentsOf: $0) }
        let env = WorkspaceEnvironment(staging: true, library: library)
        var project = Project(); project.name = "Booking app"; project.participants = ["claude"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.title = "Claude"; room.recipient = "claude"; room.focusedAgent = "claude"
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project])
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let transport = PolishFourTransport()
        let store = ConversationStore(directory: library, transportFactory: { _, _ in transport }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        check(store.storageError == nil, "synthetic library opens")
        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while !condition() {
                guard ContinuousClock.now < deadline else { throw nativeFailure("Polish 4 fixture timed out") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        await store.start()
        try await wait { !store.connecting && store.seats["claude"]?.state == "connected" }
        let marker = "POLISH4-OUTGOING-MESSAGE"
        store.setDraft(marker, for: store.conversation.id); store.send()
        try await wait { !transport.requests.isEmpty && !store.busy && store.conversation.messages.contains { $0.author == "Claude" && $0.state == "completed" } }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
        let wire = try encoder.encode(transport.requests)
        let text = String(decoding: wire, as: UTF8.self)
        check(transport.requests.count == 1 && transport.requests[0].text.contains(marker), "positive control: the one outgoing request carries the message")
        check(transport.requests.allSatisfy { $0.attachments.isEmpty }, "no avatar picture is an outgoing attachment")
        check((savedBytes + sourceBytes).allSatisfy { wire.range(of: $0) == nil && !text.contains($0.base64EncodedString()) }, "no avatar picture's bytes appear raw or base64 in any outgoing field")
        check(!text.contains("Teammate Avatars") && !text.contains(TeammateAvatarPictures.folder.path) && !text.contains("synthetic-blue") && !text.contains("synthetic-orange"), "no avatar file or folder path appears in any outgoing field")
        check(try ["claude", "eve"].map { try Data(contentsOf: TeammateAvatarPictures.url($0)!) } == savedBytes, "the pictures are unchanged after the send")

        // MARK: 3. Chat shows the name only; the receipt stays stored
        print("== 3. Chat name line")
        guard let reply = store.conversation.messages.last(where: { $0.author == "Claude" && $0.state == "completed" }) else { throw nativeFailure("no finished reply") }
        check(reply.detail == PolishFourTransport.report, "the run receipt is stored on the reply (detail)")
        check(reply.replyModel == "fixture-claude-model", "the model the provider ran is stored on the reply (replyModel)")
        check(store.lastReplyModel("claude") == "fixture-claude-model", "Teammates keeps the model as Claude's last reply")
        check(TeammateDirectory.modelColumn("claude", lastReply: store.lastReplyModel("claude")) == "Last reply: fixture-claude-model", "Teammates shows \u{201C}Last reply: fixture-claude-model\u{201D}")
        check(TeammateRunReport.isReport("Selected: a. Ran: b · Fast") && TeammateRunReport.isReport("Ran: b") && TeammateRunReport.isReport("Selected: a"), "a run receipt is recognized")
        check(!TeammateRunReport.isReport("Passed") && !TeammateRunReport.isReport("The connector sent an invalid response. Reconnect to continue.") && !TeammateRunReport.isReport(nil) && !TeammateRunReport.isReport(""),
              "anything else under a reply (Passed, a failure) still shows")
        check(between(app, "private var authorHeading", "@ViewBuilder private var messageAvatar")?.contains("replyModel") == false, "the name line never reads the reply's model")
        check(!source("TeamPanel.swift").contains("Used for this reply:"), "the room's Team panel no longer names the model a reply ran")
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let mode = appearance == .darkAqua ? "dark" : "light"
            let (window, view) = host(TranscriptMessageRow(message: reply, query: "", selectedHit: nil, seat: nil, reduceMotion: true).frame(width: 700).padding(16),
                                      size: NSSize(width: 732, height: 170), appearance: appearance)
            let rep = bitmap(view)
            save(rep, "reply-\(mode)")
            let lines = read(rep, host: view)
            check(has(lines, "Claude") && has(lines, "booking form"), "\(mode) reply: the name and the reply are drawn")
            check(!has(lines, "fixture-claude-model") && !has(lines, "Selected") && !has(lines, "Ran:") && !lines.contains { $0.text.contains("Claude ·") }, "\(mode) reply: no model and no Selected/Ran line (read: \(lines.map(\.text).joined(separator: " | ")))")
            unmount(window)
        }
        var passed = reply; passed.detail = "Passed"; passed.replyModel = nil
        let (pw, pv) = host(TranscriptMessageRow(message: passed, query: "", selectedHit: nil, seat: nil, reduceMotion: true).frame(width: 700).padding(16), size: NSSize(width: 732, height: 190))
        check(has(read(bitmap(pv), host: pv), "Passed"), "a detail that isn't a receipt is still drawn")
        unmount(pw)

        // MARK: 4. Hover actions
        print("== 4. Hover actions")
        let card = between(app, "// Secondary actions appear on hover", ".opacity(TranscriptCardActions.visible") ?? ""
        check(card.contains("CopyFeedbackButton(text: message.text, title: \"Copy message\")") && card.contains("MessageShareButton(kind: .message"), "the card's hover actions are Copy and Share")
        check(card.components(separatedBy: "Button(").count - 1 == 2 && card.components(separatedBy: "Button").count - 1 == 2 && !card.contains("Menu"), "nothing else sits in the hover actions (not even hidden)")
        check(!all.contains("Share to Today…\")") && !all.contains("TodayShareButton"), "Share to Today is removed from the app, not hidden")
        let menu = between(app, ".contextMenu {\n                // Moved here from the card's hover row", "Save to Forge") ?? ""
        check(menu.contains("Button(\"Send to Builder…\") { [store] in store.prepareBuilder(text) }"), "Send to Builder… is in the message's right-click menu")
        check(!between(app, "private var standardBody", "private func label(")!.contains("Builder…"), "Send to Builder… is not on the card")

        // MARK: 5. Sidebar connectors and Settings titles
        print("== 5. Sidebar and Settings titles")
        let row = between(source("SidebarRoomStatus.swift"), "struct SidebarParticipantRow", "private var connectionMenu") ?? "Path"
        check(!row.contains("Path") && !row.contains("addLine") && !row.contains(".stroke("), "sidebar teammate rows draw no L-bracket connector")
        let sidebar = between(app, "private var sidebar: some View", "private var sidebarFooter") ?? "Path"
        check(!sidebar.contains("Path {") && !sidebar.contains("addLine"), "the sidebar draws no connector lines")
        SettingsNavigation.shared.show(.general, teammate: "all")
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let mode = appearance == .darkAqua ? "dark" : "light"
            for section in AppSettingsSection.allCases {
                SettingsNavigation.shared.show(section, teammate: "all")
                let size = NSSize(width: 1184, height: 794)
                let (window, view) = host(UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: size), size: size, appearance: appearance)
                settle(view)
                let rep = bitmap(view)
                save(rep, "settings-\(section.rawValue)-\(mode)")
                // The page area only (right of the Settings list), near the top.
                let lines = read(rep, host: view, in: CGRect(x: 270, y: 0, width: size.width - 270, height: 170))
                // OCR may slip one letter of a big title (the run at 40322ff read "Mеmory" with a
                // Cyrillic е, and "leammates"), so one edit is allowed. The 18 pt height still has to hold.
                let title = lines.first { oneEditAway($0.text.trimmingCharacters(in: .whitespaces).lowercased(), section.title.lowercased()) }
                check(title.map { $0.box.height >= 18 } == true, "\(mode) \(section.title): the page shows its title above its content (\(title.map { "\(Int($0.box.height)) pt tall at y \(Int($0.box.minY))" } ?? "not read: " + lines.map(\.text).joined(separator: " | ")))")
                unmount(window)
            }
        }

        // MARK: 6. Fixed clock
        print("== 6. Fixed clock")
        let fixed = Date(timeIntervalSince1970: 1_795_294_800)
        let seat = Seat(state: "connected", message: "Connected", active: true, activity: "Replying", startedAt: fixed.addingTimeInterval(-14 * 60), lastEventAt: fixed.addingTimeInterval(-12 * 60))
        let note = StalledReplyNote(seat: seat, actions: StalledReplyActions(name: "Eve", accountSignedIn: true, stop: {}, openTeam: {})).frame(width: 640).padding(16)
        let (fw, fv) = host(note.environment(\.silkwireFixedNow, fixed), size: NSSize(width: 672, height: 170))
        let fixedLines = read(bitmap(fv), host: fv)
        check(has(fixedLines, "for 12 min"), "with a fixed clock the stalled card reads 12 min (\(fixedLines.map(\.text).joined(separator: " | ")))")
        unmount(fw)
        let (lw, lv) = host(note, size: NSSize(width: 672, height: 170))
        let liveLines = read(bitmap(lv), host: lv)
        check(has(liveLines, "No new output") && !has(liveLines, "for 12 min"), "without it the same card reads the live clock (positive control)")
        unmount(lw)
        check(!source("TeamPanel.swift").contains("TimelineView(.periodic(from: .now, by: 30))") && !source("ConnectionsView.swift").contains("TimelineView(.periodic(from: .now, by: 30))")
              && !source("TeammatePage.swift").contains("TimelineView(.periodic(from: .now, by: 30))") && !source("StudioControls.swift").contains("TimelineView(.periodic(from: .now, by: 30))"),
              "every minute-counting view uses the one clock (SilkwireClock)")

        try? pictures.reset("claude"); try? pictures.reset("eve")
        print("PolishFourTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
