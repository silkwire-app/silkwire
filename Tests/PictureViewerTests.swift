import Foundation
import AppKit
import ImageIO
import CoreGraphics

// picture-viewer-1: the picture viewer's pan, zoom and sizes, the scale Silkwire's own
// screenshots record, and editable copies that never touch the library's picture.
// Synthetic pictures and the suite's own synthetic root only; no other app is opened.
@main struct PictureViewerTests {
    static var failures = 0, passes = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { passes += 1; print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    static func near(_ a: CGFloat, _ b: CGFloat, _ tolerance: CGFloat = 0.01) -> Bool { abs(a - b) <= tolerance }
    static func near(_ a: CGPoint, _ b: CGPoint, _ tolerance: CGFloat = 0.01) -> Bool { near(a.x, b.x, tolerance) && near(a.y, b.y, tolerance) }

    /// A synthetic picture: left half light, right half dark (two themes side by side), with
    /// an optional recorded DPI.
    static func sheet(_ width: Int, _ height: Int, dpi: Double?) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.96, green: 0.96, blue: 0.94, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(red: 0.07, green: 0.09, blue: 0.16, alpha: 1)); context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, dpi.map { [kCGImagePropertyDPIWidth: $0, kCGImagePropertyDPIHeight: $0] as CFDictionary })
        _ = CGImageDestinationFinalize(destination)
        return data as Data
    }
    static func scrollEvent(dx: Int32, dy: Int32, device: String, command: Bool = false) -> NSEvent {
        let wheel = device == "wheel"
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: wheel ? .line : .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)!
        if !wheel {
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(CGEventField(rawValue: 99)!, value: 1) // kCGScrollPhaseBegan: the swipe's first event
        }
        if command { cg.flags = .maskCommand }
        cg.location = CGPoint(x: 400, y: 300)
        return NSEvent(cgEvent: cg)!
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let window = CGSize(width: 1000, height: 700)

        // 1. A picture bigger than the window pans in all four directions, on the first event.
        do {
            var v = PictureViewport(pixels: CGSize(width: 4000, height: 3000), recordedScale: nil, view: window)
            check(v.fitting && v.shows(.fit) && !v.canPan, "a large picture opens at Fit, whole, with nothing to pan (\(v.percent)%)")
            v.show(.pixels)
            check(v.zoom == 1 && v.shows(.pixels) && v.canPanX && v.canPanY && v.percent == 100, "100% pixels: one picture pixel per point, bigger than the window both ways")
            let start = v.center
            v.scroll(dx: 0, dy: -30, precise: true, command: false, at: .zero)
            check(near(v.center.y, start.y + 30), "swipe up: the picture moves up 30 points on the first event (shows lower down)")
            v.scroll(dx: 0, dy: 30, precise: true, command: false, at: .zero)
            check(near(v.center, start), "swipe down: back where it was")
            v.scroll(dx: -45, dy: 0, precise: true, command: false, at: .zero)
            check(near(v.center.x, start.x + 45), "swipe left: the picture moves left (shows further right)")
            v.scroll(dx: 45, dy: 0, precise: true, command: false, at: .zero)
            check(near(v.center, start), "swipe right: back where it was")
            v.scroll(dx: 0, dy: -1, precise: false, command: false, at: .zero)
            check(near(v.center.y, start.y + PictureViewport.lineStep), "one scroll-wheel line moves \(PictureViewport.lineStep) points")
            v.scroll(dx: 1, dy: 1, precise: false, command: false, at: .zero)
            check(near(v.center.x, start.x - PictureViewport.lineStep) && near(v.center.y, start.y), "wheel lines sideways and diagonally move too")
            for _ in 0..<1000 { v.pan(by: CGVector(dx: 500, dy: 500)) }
            check(near(v.imageRect.minX, 0) && near(v.imageRect.minY, 0), "panning stops at the top-left edge (no empty space)")
            for _ in 0..<1000 { v.pan(by: CGVector(dx: -500, dy: -500)) }
            check(near(v.imageRect.maxX, window.width) && near(v.imageRect.maxY, window.height), "and at the bottom-right edge")
            let fitted = PictureViewport(pixels: CGSize(width: 4000, height: 3000), recordedScale: nil, view: window)
            var still = fitted
            still.scroll(dx: 40, dy: 40, precise: true, command: false, at: .zero)
            check(still == fitted, "a picture that fits is not moved by a swipe")
            var wide = PictureViewport(pixels: CGSize(width: 4000, height: 300), recordedScale: nil, view: window)
            wide.show(.pixels)
            let wideStart = wide.center
            wide.scroll(dx: -20, dy: -20, precise: true, command: false, at: .zero)
            check(wide.canPanX && !wide.canPanY && near(wide.center.x, wideStart.x + 20) && near(wide.center.y, 150), "a wide strip pans sideways only and stays centered vertically")
        }

        // 2. Zoom: toward the pointer (pinch, ⌘-scroll), toward the middle (buttons, keys).
        do {
            var v = PictureViewport(pixels: CGSize(width: 4000, height: 3000), recordedScale: nil, view: window)
            let pointer = CGPoint(x: 800, y: 200)
            func spot(_ v: PictureViewport, _ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - v.imageRect.minX) / v.zoom, y: (p.y - v.imageRect.minY) / v.zoom) }
            let before = spot(v, pointer), fitZoom = v.zoom
            v.pinch(1.0, at: pointer)
            check(near(v.zoom, fitZoom * 2, 0.0001) && near(spot(v, pointer), before, 0.5), "pinch doubles the zoom and keeps the spot under the pointer (\(Int((fitZoom * 100).rounded()))% → \(v.percent)%)")
            let pinched = v.zoom
            let before2 = spot(v, pointer)
            v.scroll(dx: 0, dy: 10, precise: true, command: true, at: pointer)
            check(v.zoom > pinched && near(spot(v, pointer), before2, 0.5), "⌘-scroll zooms in toward the pointer")
            v.scroll(dx: 0, dy: -10, precise: true, command: true, at: pointer)
            check(near(v.zoom, pinched, 0.0001), "⌘-scroll the other way zooms back out")
            let middle = CGPoint(x: window.width / 2, y: window.height / 2)
            let centerSpot = spot(v, middle)
            v.step(in: true)
            check(near(v.zoom, 0.5) && near(spot(v, middle), centerSpot, 0.5), "+ goes to the next stop (50%) toward the middle of what is shown")
            v.step(in: true); v.step(in: true)
            check(near(v.zoom, 0.75), "+ again: 66.7%, 75%")
            v.step(in: false)
            check(near(v.zoom, 2.0 / 3), "− steps back down")
            for _ in 0..<20 { v.step(in: false) }
            check(v.fitting && v.shows(.fit), "− all the way ends at Fit")
            for _ in 0..<40 { v.step(in: true) }
            check(v.zoom == PictureViewport.maxZoom, "+ stops at \(Int(PictureViewport.maxZoom * 100))%")
            v.fit()
            let target = CGPoint(x: 700, y: 400)
            let picked = spot(v, target)
            v.doubleClick(at: target)
            check(v.zoom == 1 && near(spot(v, target), picked, 0.5), "double-click at Fit zooms in on that spot (100% pixels)")
            v.doubleClick(at: target)
            check(v.fitting && v.shows(.fit), "double-click again returns to Fit")
        }

        // 3. Two themes side by side on a 2× sheet: zoom in on the right half, swipe across to the
        //    left half, and the zoom stays the same.
        do {
            var v = PictureViewport(pixels: CGSize(width: 2880, height: 1800), recordedScale: 2, view: window)
            check(v.sizes == [.fit, .screen, .pixels], "a 2× picture offers Fit, Screen size and 100% pixels")
            v.pinch(1.5, at: CGPoint(x: 900, y: 350))
            let zoom = v.zoom
            check(v.shownPixels.minX >= 1440, "zoomed in on the dark right half (\(v.percent)%, shows x \(Int(v.shownPixels.minX))…\(Int(v.shownPixels.maxX)))")
            var events = 0
            while v.shownPixels.maxX > 1440, events < 400 { v.scroll(dx: 12, dy: 0, precise: true, command: false, at: .zero); events += 1 }
            check(v.shownPixels.maxX <= 1440 && v.zoom == zoom, "swiping across reaches the light left half in \(events) events, zoom still \(v.percent)%")
        }

        // 4. Sizes: Screen size only when the file records a scale.
        do {
            var v = PictureViewport(pixels: CGSize(width: 2880, height: 1800), recordedScale: 2, view: CGSize(width: 2000, height: 1400))
            v.show(.screen)
            check(v.zoom == 0.5 && v.shows(.screen) && v.screenPoints == CGSize(width: 1440, height: 900) && v.percent == 50,
                  "Screen size on a 2× picture is half its pixel size: 1440 × 900 points")
            check(v.shown == [.fit, .screen], "in a window it fits at exactly that size, both Fit and Screen size show as selected")
            v.show(.pixels)
            check(v.zoom == 1 && v.shows(.pixels), "100% pixels on the same picture is twice that")
            let fit = PictureViewport(pixels: CGSize(width: 800, height: 600), recordedScale: 2, view: window)
            check(fit.zoom == 0.5, "Fit never enlarges past Screen size (a small 2× picture fits at 50%)")
            let none = PictureViewport(pixels: CGSize(width: 2880, height: 1800), recordedScale: nil, view: window)
            check(none.sizes == [.fit, .pixels] && none.screenPoints == nil, "no recorded scale: only Fit and 100% pixels")
            check(PictureScale.recorded(in: sheet(200, 100, dpi: 144)) == 2, "a PNG at 144 DPI records 2×")
            check(PictureScale.recorded(in: sheet(200, 100, dpi: 216)) == 3, "216 DPI records 3×")
            check(PictureScale.recorded(in: sheet(200, 100, dpi: nil)) == nil, "a PNG with no resolution records no scale")
            check(PictureScale.recorded(in: sheet(200, 100, dpi: 72)) == nil, "72 DPI is 1×, the same as 100% pixels: no separate Screen size")
            check(PictureScale.recorded(in: sheet(200, 100, dpi: 300)) == nil, "a 300 DPI print resolution is not a screen scale")
            let media = FolderMedia(directory: TestIsolation.place(.library).appendingPathComponent("Media", isDirectory: true))
            try FileManager.default.createDirectory(at: media.directory, withIntermediateDirectories: true)
            let bytes = sheet(2880, 1800, dpi: 144)
            let stored = Attachment(id: UUID(), name: "Themes.png", mimeType: "image/png", storedSHA256: try media.store(bytes), byteCount: bytes.count, media: media)
            let opened = await PictureLoader.shared.opened(stored)
            check(opened?.image.width == 2880 && opened?.recordedScale == 2, "opening a stored picture gives its full pixels and its recorded 2×")
            let plain = Attachment(name: "Plain.png", mimeType: "image/png", data: sheet(300, 200, dpi: nil))
            check(await PictureLoader.shared.opened(plain)?.recordedScale == nil, "a picture with no recorded scale opens without one")
        }

        // 5. Silkwire's own screenshots record their capture scale.
        do {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2560, pixelsHigh: 1600, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = NSSize(width: 1280, height: 800)
            let snapshot = NSImage(size: NSSize(width: 1280, height: 800)); snapshot.addRepresentation(rep)
            let png = NativeWebInspector.snapshotPNG(snapshot, points: CGSize(width: 1280, height: 800))
            check(png.flatMap(PictureScale.recorded(in:)) == 2, "a web inspection or preview snapshot of a 1280-point page at 2560 pixels records 2×")
            let oneX = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1280, pixelsHigh: 800, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            let plainImage = NSImage(size: NSSize(width: 1280, height: 800)); plainImage.addRepresentation(oneX)
            check(NativeWebInspector.snapshotPNG(plainImage, points: CGSize(width: 1280, height: 800)).flatMap(PictureScale.recorded(in:)) == nil, "the same page captured at 1× records 1× (no Screen size)")
            let reduced = png.flatMap { NativeWebInspector.previewPNG($0, points: 1280) }
            check(reduced.flatMap(PictureScale.recorded(in:)) == nil, "the 2 MB fallback at 1280 pixels for a 1280-point page records 1×")
            let mobile = NativeWebInspector.previewPNG(sheet(1560, 3376, dpi: 288), points: 390)
            check(mobile != nil && mobile.flatMap(PictureScale.recorded(in:)) == nil,
                  "a mobile fallback at 1280 pixels for a 390-point page is 3.28×, outside a screen scale, so it offers no Screen size")
            let shotContext = CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let shot = try NativeComputerDriver.encode(shotContext.makeImage()!, frame: CGRect(x: 0, y: 0, width: 600, height: 400), backend: "test")
            check(PictureScale.recorded(in: shot.png) == 2, "a computer-control screenshot of a 600-point window at 1200 pixels records 2×")
        }

        // 6. The canvas: real NSEvents from a Magic Mouse, a trackpad and a wheel move the picture
        //    on their first event; ⌘-scroll and the keys zoom.
        do {
            let model = PictureViewerModel()
            let canvas = PictureCanvasView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
            canvas.model = model; model.canvas = canvas
            model.start(pixels: CGSize(width: 4000, height: 3000), recordedScale: nil)
            model.change { $0.show(.pixels) }
            for (device, dx, dy) in [("magicMouse", 0, -25), ("magicMouse", 0, 25), ("magicMouse", -25, 0), ("magicMouse", 25, 0), ("trackpad", 0, -25), ("wheel", 0, -1), ("wheel", -1, 0)] {
                let before = model.viewport!.center
                let event = scrollEvent(dx: Int32(dx), dy: Int32(dy), device: device)
                canvas.scrollWheel(with: event)
                let after = model.viewport!.center
                let moved = CGPoint(x: before.x - after.x, y: before.y - after.y)
                let expected = CGPoint(x: event.scrollingDeltaX * (event.hasPreciseScrollingDeltas ? 1 : PictureViewport.lineStep), y: event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : PictureViewport.lineStep))
                check(moved != .zero && near(moved, expected, 0.01), "\(device) event (phase \(event.phase.rawValue), precise \(event.hasPreciseScrollingDeltas)) dx \(dx) dy \(dy): moved \(moved.x),\(moved.y) on its first event")
            }
            let zoom = model.viewport!.zoom
            canvas.scrollWheel(with: scrollEvent(dx: 0, dy: 20, device: "magicMouse", command: true))
            check(model.viewport!.zoom > zoom, "⌘ with a swipe zooms instead of panning")
            func key(_ characters: String, command: Bool = true) -> NSEvent {
                NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? .command : [], timestamp: 0, windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0)!
            }
            check(canvas.performKeyEquivalent(with: key("0")) && model.viewport!.shows(.pixels), "⌘0 shows 100% pixels")
            check(canvas.performKeyEquivalent(with: key("=")) && near(model.viewport!.zoom, 1.5), "⌘= zooms in")
            check(canvas.performKeyEquivalent(with: key("+")) && near(model.viewport!.zoom, 2), "⌘+ (with Shift) zooms in too")
            check(canvas.performKeyEquivalent(with: key("-")) && near(model.viewport!.zoom, 1.5), "⌘− zooms out")
            check(canvas.performKeyEquivalent(with: key("9")) && model.viewport!.fitting, "⌘9 fits")
            check(!canvas.performKeyEquivalent(with: key("w")), "other ⌘ keys are left alone")
            check(PictureCanvasView.zoomKey(key("=", command: false)) == nil, "= without ⌘ is not a zoom key")
            canvas.setFrameSize(NSSize(width: 600, height: 400))
            check(model.viewport!.view == CGSize(width: 1000, height: 700), "a new size is not published during layout (SwiftUI forbids it)")
            for _ in 0..<50 where model.viewport!.view != CGSize(width: 600, height: 400) { try await Task.sleep(for: .milliseconds(10)) }
            check(model.viewport!.fitting && model.viewport!.view == CGSize(width: 600, height: 400), "at Fit, a resized window keeps the picture fitted")
        }

        // 7. Copies for other apps: new files, the library's picture never changes.
        do {
            let media = FolderMedia(directory: TestIsolation.place(.library).appendingPathComponent("Media", isDirectory: true))
            let bytes = sheet(640, 400, dpi: 144)
            let sha = try media.store(bytes)
            let original = Attachment(id: UUID(), name: "Theme sheet.png", mimeType: "image/png", storedSHA256: sha, byteCount: bytes.count, media: media)
            let mediaFile = media.url(for: sha)
            let mediaInode = try FileManager.default.attributesOfItem(atPath: mediaFile.path)[.systemFileNumber] as? Int
            let folder = PictureCopies.folder()
            check(folder.path.hasPrefix(TestIsolation.place(.home).path), "copies go to Pictures/Silkwire Copies in this suite's own home: \(folder.path)")
            var openedWith: [(URL, String)] = []
            PictureApps.opener = { openedWith.append(($0, $1.name)) }
            defer { PictureApps.opener = nil }
            // Permissions read straight from the file system (lstat: a link is never followed).
            func status(_ url: URL) -> (mode: mode_t, owner: uid_t, directory: Bool)? {
                var value = stat(); guard lstat(url.path, &value) == 0 else { return nil }
                return (value.st_mode & 0o7777, value.st_uid, value.st_mode & S_IFMT == S_IFDIR)
            }
            func octal(_ mode: mode_t?) -> String { mode.map { String($0, radix: 8) } ?? "missing" }
            check(status(folder) == nil, "this suite's home starts with no Silkwire Copies folder")
            let copy = try PictureCopies.copy(original)
            PictureApps.open(copy, in: PictureApps.App(url: URL(fileURLWithPath: "/System/Applications/Preview.app"), name: "Preview")) { _ in }
            check(copy.lastPathComponent == "Theme sheet.png" && copy.deletingLastPathComponent() == folder && (try? Data(contentsOf: copy)) == bytes, "Open in Preview writes a byte-identical copy: \(copy.lastPathComponent)")
            check(openedWith.count == 1 && openedWith[0].0 == copy && openedWith[0].0.path != mediaFile.path, "the app is handed the copy, never the library's file")
            let madeFolder = status(folder), madeCopy = status(copy)
            check(madeFolder?.directory == true && madeFolder?.mode == 0o700 && madeFolder?.owner == getuid(),
                  "after Open in Preview, the Silkwire Copies folder Silkwire made is owner-only: \(octal(madeFolder?.mode))")
            check(madeCopy?.directory == false && madeCopy?.mode == 0o600 && madeCopy?.owner == getuid(),
                  "after Open in Preview, the copy is owner-only: \(octal(madeCopy?.mode))")
            check(FileManager.default.isReadableFile(atPath: copy.path) && FileManager.default.isWritableFile(atPath: copy.path), "the copy is readable and editable by its owner")
            // Whatever the umask (even 000, which would leave a new file world-writable), the
            // folder and copies come out exactly 0700 and 0600.
            let looseFolder = TestIsolation.place(.home).appendingPathComponent("Loose umask/Silkwire Copies", isDirectory: true)
            let previous = umask(0)
            let loose = Result { try PictureCopies.write(bytes, name: "Loose.png", mimeType: "image/png", in: looseFolder) }
            umask(previous)
            let looseCopy = try loose.get()
            check(status(looseFolder)?.mode == 0o700 && status(looseCopy)?.mode == 0o600,
                  "with umask 000 the folder is still 0700 and the copy 0600: \(octal(status(looseFolder)?.mode)), \(octal(status(looseCopy)?.mode))")
            // A folder that already exists keeps the permissions its owner gave it; copies are 0600.
            let ownFolder = TestIsolation.place(.home).appendingPathComponent("Own choice/Silkwire Copies", isDirectory: true)
            try FileManager.default.createDirectory(at: ownFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            let inOwn = try PictureCopies.write(bytes, name: "Kept.png", mimeType: "image/png", in: ownFolder)
            check(status(ownFolder)?.mode == 0o755 && status(inOwn)?.mode == 0o600,
                  "an existing folder keeps its own permissions (\(octal(status(ownFolder)?.mode))) and the copy in it is 0600 (\(octal(status(inOwn)?.mode)))")
            // A file where the folder should be is refused; nothing is written through it.
            let blocked = TestIsolation.place(.home).appendingPathComponent("Blocked/Silkwire Copies")
            try FileManager.default.createDirectory(at: blocked.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("not a folder".utf8).write(to: blocked)
            var blockedRefused = false
            do { _ = try PictureCopies.write(bytes, name: "Nope.png", mimeType: "image/png", in: blocked) } catch { blockedRefused = true }
            check(blockedRefused && (try? Data(contentsOf: blocked)) == Data("not a folder".utf8), "a file in the folder's place is refused and left alone")
            // "Edit and save" in the other app: the copy changes on disk (a save may replace it).
            try sheet(320, 200, dpi: nil).write(to: copy, options: .atomic)
            let reopened = await PictureLoader.shared.opened(original)
            check((try? original.readData()) == bytes && reopened?.image.width == 640 && reopened?.recordedScale == 2,
                  "after the copy is edited and saved, reopening the picture in the room shows it unchanged")
            check((try? Data(contentsOf: mediaFile)) == bytes && (try? FileManager.default.attributesOfItem(atPath: mediaFile.path)[.systemFileNumber] as? Int) == mediaInode,
                  "the library's file is the same file with the same bytes")
            let second = try PictureCopies.copy(original)
            check(second.lastPathComponent == "Theme sheet 2.png" && (try? Data(contentsOf: copy)) != bytes, "a second copy never overwrites the first (edited) one: \(second.lastPathComponent)")
            check(status(second)?.mode == 0o600 && status(folder)?.mode == 0o700, "a later copy is 0600 too, and the folder stays 0700")
            check(PictureCopies.fileName("../../etc/passwd", mimeType: "image/png") == ("passwd", "png"), "a name can't leave the copies folder")
            check(PictureCopies.fileName(".hidden.png", mimeType: "image/png") == ("hidden", "png"), "a copy is never a hidden file")
            check(PictureCopies.fileName("photo.jpg", mimeType: "image/jpeg") == ("photo", "jpg") && PictureCopies.fileName("Pasted image", mimeType: "image/png") == ("Pasted image", "png"), "the copy ends in the picture's own type")
            let unreadable = Attachment(id: UUID(), name: "Gone.png", mimeType: "image/png", storedSHA256: String(repeating: "a", count: 64), byteCount: 10, media: media)
            var refused = false
            do { _ = try PictureCopies.copy(unreadable) } catch { refused = true }
            check(refused, "an unreadable picture makes no copy")
        }

        print("\(passes) passed, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
