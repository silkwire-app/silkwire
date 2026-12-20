import AppKit
import Combine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// picture-viewer-1: the window a picture opens in when it is clicked in a room.
//
// - Pan: whenever the picture is bigger than the window, every scroll event moves it at once,
//   from its first event: a trackpad or Magic Mouse swipe (phased, precise deltas, momentum
//   included) or a scroll wheel (line deltas), in any direction. Click-and-drag pans too.
// - Zoom: pinch and ⌘-scroll zoom toward the pointer; − and + (⌘− and ⌘+) toward the middle of
//   what is shown; double-click zooms in on that spot, and again returns to Fit.
// - Sizes: Fit, 100% pixels (one picture pixel per point, ⌘0) and, only when the file records a
//   screen scale, Screen size (the pixel size divided by that scale).
// - Open in Preview / Open With…: the app opens an editable copy written to Pictures/Silkwire
//   Copies. The original in the library is never handed to another app, moved or changed.

/// What part of a picture is shown, and how big. A pure value: every gesture becomes one of
/// its changes, so the rules are tested without a window.
///
/// Coordinates: `view` points with the origin at the top left (y down); `center` is the
/// picture pixel shown at the middle of the view. `zoom` is points per picture pixel, so 1 is
/// "100% pixels" and the label shows zoom × 100.
struct PictureViewport: Equatable {
    let pixels: CGSize
    /// The screen scale the file records (2 for a Retina capture), or nil.
    let recordedScale: CGFloat?
    private(set) var view: CGSize
    private(set) var zoom: CGFloat
    private(set) var center: CGPoint
    /// True while the picture follows the window as Fit (a resize keeps it fitted).
    private(set) var fitting: Bool

    static let maxZoom: CGFloat = 32
    /// Points one scroll-wheel line moves the picture (a wheel reports lines, not points).
    static let lineStep: CGFloat = 20
    /// ⌘-scroll: the zoom grows by this factor per point scrolled.
    static let scrollZoomBase: CGFloat = 1.01
    /// Zoom stops for − and + (Fit and Screen size are added to them).
    static let stops: [CGFloat] = [0.05, 0.1, 0.125, 1.0 / 6, 0.25, 1.0 / 3, 0.5, 2.0 / 3, 0.75, 1, 1.5, 2, 3, 4, 6, 8, 12, 16, 24, 32]

    init(pixels: CGSize, recordedScale: CGFloat?, view: CGSize) {
        self.pixels = CGSize(width: max(1, pixels.width), height: max(1, pixels.height))
        self.recordedScale = recordedScale
        self.view = view
        zoom = 1; center = .zero; fitting = true
        fit()
    }

    enum Size: String, CaseIterable { case fit, screen, pixels }

    /// The size the picture is drawn at when nothing asks otherwise: its screen size when the
    /// file records one, else one picture pixel per point.
    var naturalZoom: CGFloat { recordedScale.map { 1 / $0 } ?? 1 }
    /// Screen size: the picture as big as it was on the screen it was captured from.
    var screenZoom: CGFloat? { recordedScale.map { 1 / $0 } }
    /// The whole picture in the window, never enlarged past its natural size.
    var fitZoom: CGFloat {
        guard view.width > 0, view.height > 0 else { return naturalZoom }
        return min(view.width / pixels.width, view.height / pixels.height, naturalZoom)
    }
    var minZoom: CGFloat { min(fitZoom, 1, naturalZoom) }
    /// True when the picture is shown at this named size. Two can be true at once (a small
    /// 2× picture fits at exactly its Screen size).
    func shows(_ size: Size) -> Bool {
        switch size {
        case .fit: return fitting
        case .pixels: return Self.same(zoom, 1)
        case .screen: return screenZoom.map { Self.same(zoom, $0) } ?? false
        }
    }
    /// The named sizes shown right now.
    var shown: [Size] { sizes.filter(shows) }
    var sizes: [Size] { recordedScale == nil ? [.fit, .pixels] : [.fit, .screen, .pixels] }
    var percent: Int { Int((zoom * 100).rounded()) }
    /// Screen size in points (pixel size divided by the recorded scale).
    var screenPoints: CGSize? { recordedScale.map { CGSize(width: (pixels.width / $0).rounded(), height: (pixels.height / $0).rounded()) } }
    /// Where the whole picture lies in the view.
    var imageRect: CGRect {
        CGRect(x: view.width / 2 - center.x * zoom, y: view.height / 2 - center.y * zoom, width: pixels.width * zoom, height: pixels.height * zoom)
    }
    /// The part of the picture shown, in picture pixels.
    var shownPixels: CGRect { imageRect.intersection(CGRect(origin: .zero, size: view)).offsetBy(dx: -imageRect.minX, dy: -imageRect.minY).applying(CGAffineTransform(scaleX: 1 / zoom, y: 1 / zoom)) }
    var canPanX: Bool { pixels.width * zoom > view.width + 0.5 }
    var canPanY: Bool { pixels.height * zoom > view.height + 0.5 }
    var canPan: Bool { canPanX || canPanY }

    static func same(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= max(a, b) * 0.001 }

    // MARK: Changes

    mutating func fit() {
        zoom = fitZoom; center = CGPoint(x: pixels.width / 2, y: pixels.height / 2); fitting = true
    }
    mutating func resize(to size: CGSize) {
        guard size != view else { return }
        view = size
        if fitting { fit() } else { zoom = max(zoom, minZoom); clamp() }
    }
    /// Moves the picture by `delta` points on screen (it follows the fingers, the wheel or the
    /// pointer). An axis on which the whole picture is visible does not move.
    mutating func pan(by delta: CGVector) {
        guard delta.dx.isFinite, delta.dy.isFinite else { return }
        center.x -= delta.dx / zoom; center.y -= delta.dy / zoom
        clamp()
    }
    /// Zooms to `target`, keeping the picture point under `anchor` (view points) where it is;
    /// without an anchor, toward the middle of what is shown.
    mutating func zoom(to target: CGFloat, anchor: CGPoint? = nil) {
        guard target.isFinite, target > 0 else { return }
        let new = min(Self.maxZoom, max(minZoom, target))
        let a = anchor ?? CGPoint(x: view.width / 2, y: view.height / 2)
        let rect = imageRect
        // The picture pixel under the anchor, before.
        let spot = CGPoint(x: (a.x - rect.minX) / zoom, y: (a.y - rect.minY) / zoom)
        zoom = new; fitting = false
        center = CGPoint(x: spot.x - (a.x - view.width / 2) / new, y: spot.y - (a.y - view.height / 2) / new)
        clamp()
        if Self.same(zoom, fitZoom), !canPan { fit() }
    }
    mutating func show(_ size: Size) {
        switch size {
        case .fit: fit()
        case .pixels: zoom(to: 1)
        case .screen: if let screenZoom { zoom(to: screenZoom) }
        }
    }
    /// The next stop up (or down) from the zoom shown, toward the middle of the view.
    mutating func step(in: Bool) {
        let marks = (Self.stops + [fitZoom] + (screenZoom.map { [$0] } ?? [])).sorted()
        let next = `in` ? marks.first { $0 > zoom * 1.001 } : marks.last { $0 < zoom / 1.001 }
        guard let next else { return }
        if !`in`, next <= fitZoom * 1.001 { fit(); return }
        zoom(to: next)
    }
    /// Pinch: the zoom grows by (1 + magnification), toward the pointer.
    mutating func pinch(_ magnification: CGFloat, at point: CGPoint) {
        guard magnification.isFinite, magnification > -1 else { return }
        zoom(to: zoom * (1 + magnification), anchor: point)
    }
    /// One scroll event. `precise`: trackpad and Magic Mouse deltas are points; a wheel's are
    /// lines. With ⌘ it zooms toward the pointer; otherwise it pans, from the first event.
    mutating func scroll(dx: CGFloat, dy: CGFloat, precise: Bool, command: Bool, at point: CGPoint) {
        let step: CGFloat = precise ? 1 : Self.lineStep
        if command {
            let amount = (abs(dy) >= abs(dx) ? dy : dx) * step
            guard amount != 0 else { return }
            zoom(to: zoom * pow(Self.scrollZoomBase, amount), anchor: point)
        } else {
            pan(by: CGVector(dx: dx * step, dy: dy * step))
        }
    }
    /// Double-click (or a two-finger double tap): from Fit, zoom in on that spot; otherwise
    /// back to Fit.
    mutating func doubleClick(at point: CGPoint) {
        guard fitting || Self.same(zoom, fitZoom) else { fit(); return }
        let candidates = ([screenZoom, 1].compactMap { $0 }).sorted()
        let target = candidates.first { $0 >= fitZoom * 1.5 } ?? fitZoom * 2
        zoom(to: target, anchor: point)
    }

    private mutating func clamp() {
        let width = pixels.width * zoom, height = pixels.height * zoom
        if width <= view.width { center.x = pixels.width / 2 } else {
            let half = view.width / 2 / zoom
            center.x = min(pixels.width - half, max(half, center.x))
        }
        if height <= view.height { center.y = pixels.height / 2 } else {
            let half = view.height / 2 / zoom
            center.y = min(pixels.height - half, max(half, center.y))
        }
    }
}

/// The screen scale a picture file records: its resolution (DPI) divided by 72. A Retina
/// screenshot records 144 DPI, so 2×. Only a screen-like scale counts: none recorded, 72 DPI
/// (1×, the same as 100% pixels) and print resolutions (a 300 DPI scan) give nil, so the
/// viewer offers no Screen size for them.
enum PictureScale {
    static let usable: ClosedRange<CGFloat> = 0.5...3
    static func recorded(in properties: [CFString: Any]) -> CGFloat? {
        guard let x = (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue, x.isFinite, x > 0 else { return nil }
        let y = (properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue ?? x
        guard y.isFinite, y > 0, abs(x - y) <= max(x, y) * 0.01 else { return nil }
        let scale = (CGFloat(x) / 72 * 1000).rounded() / 1000
        guard usable.contains(scale), abs(scale - 1) > 0.01 else { return nil }
        return scale
    }
    static func recorded(in data: Data) -> CGFloat? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        return recorded(in: properties)
    }
    /// A PNG of `image` that records `scale` (picture pixels per point) as its resolution, so
    /// the viewer can show it at the size it had on screen.
    static func png(_ image: CGImage, scale: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        var properties: [CFString: Any] = [:]
        if scale.isFinite, scale > 0 {
            let dpi = Double(72 * scale)
            properties[kCGImagePropertyDPIWidth] = dpi; properties[kCGImagePropertyDPIHeight] = dpi
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

/// Editable copies of pictures, for other apps. Each request writes a new file (never over an
/// existing one) in Pictures/Silkwire Copies, from the picture's fingerprint-checked bytes.
/// The library's own file is never opened for writing, moved or handed to another app.
enum PictureCopies {
    static func folder(_ environment: WorkspaceEnvironment = .current) -> URL {
        #if SILKWIRE_TEST_HARNESS
        return TestIsolation.place(.home).appendingPathComponent("Pictures/Silkwire Copies", isDirectory: true)
        #else
        // Private test copies and throwaway runs keep copies beside their own library.
        if environment.agentTest { return environment.library.deletingLastPathComponent().appendingPathComponent("Picture Copies", isDirectory: true) }
        if environment.diagnostic || environment.remoteTest || environment.library.path == WorkspaceEnvironment.refusedThrowaway.path || Bundle.main.bundleIdentifier == "app.silkwire.verification" {
            return environment.library.appendingPathComponent("Picture Copies", isDirectory: true)
        }
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("Pictures/Silkwire Copies", isDirectory: true)
        #endif
    }
    /// A file name that is safe and ends in the picture's own type.
    static func fileName(_ name: String, mimeType: String) -> (base: String, ext: String) {
        let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension ?? "png"
        var base = (name as NSString).lastPathComponent
        let given = (base as NSString).pathExtension.lowercased()
        if !given.isEmpty, UTType(filenameExtension: given)?.conforms(to: .image) == true { base = (base as NSString).deletingPathExtension }
        base = String(base.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":" }.map(String.init).joined())
        base = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasPrefix(".") { base.removeFirst() }
        if base.isEmpty { base = "Picture" }
        return (String(base.prefix(120)), given == ext || (given == "jpg" && ext == "jpeg") ? given : ext)
    }
    /// Copies are readable only by this Mac account: a folder Silkwire makes is owner-only
    /// (0700), and every copy is owner-only (0600). The owner can still open, edit and save
    /// them in any app, after Silkwire has quit too.
    static let folderMode: mode_t = 0o700, fileMode: mode_t = 0o600
    /// Makes the copies folder owner-only if it doesn't exist yet. A folder that already exists
    /// keeps its own permissions (whoever made it chose them); the copies in it are still 0600.
    static func prepare(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard mkdir(folder.path, folderMode) == 0 else {
            if errno == EEXIST { return }
            throw nativeFailure("Couldn't make the folder \(folder.path): " + String(cString: strerror(errno)))
        }
        // mkdir's mode passes through the umask; set it exactly, on the folder just made.
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw nativeFailure("Couldn't open the folder \(folder.path): " + String(cString: strerror(errno))) }
        defer { close(fd) }
        guard fchmod(fd, folderMode) == 0 else { throw nativeFailure("Couldn't make \(folder.path) private: " + String(cString: strerror(errno))) }
    }
    /// Writes `data` as a new owner-only file and returns it. "name.png", then "name 2.png", and so on.
    static func write(_ data: Data, name: String, mimeType: String, in folder: URL) throws -> URL {
        try prepare(folder)
        let (base, ext) = fileName(name, mimeType: mimeType)
        for index in 1...999 {
            let url = folder.appendingPathComponent((index == 1 ? base : "\(base) \(index)") + "." + ext)
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, fileMode)
            if fd < 0 { if errno == EEXIST { continue }; throw nativeFailure("Couldn't make a copy in \(folder.path): " + String(cString: strerror(errno))) }
            // Exactly 0600 whatever the umask, before a single byte is written.
            if fchmod(fd, fileMode) != 0 {
                let reason = String(cString: strerror(errno)); close(fd); unlink(url.path)
                throw nativeFailure("Couldn't make the copy private: " + reason)
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do { try handle.write(contentsOf: data); try handle.synchronize() } catch {
                try? handle.close(); unlink(url.path); throw nativeFailure("Couldn't finish the copy: " + error.localizedDescription)
            }
            try handle.close()
            return url
        }
        throw nativeFailure("Too many copies named \(base) in \(folder.path).")
    }
    /// A new copy of `attachment`, from its checked bytes.
    static func copy(_ attachment: Attachment, environment: WorkspaceEnvironment = .current) throws -> URL {
        let data: Data
        do { data = try attachment.readData() } catch { throw nativeFailure("This picture can't be read from the library, so no copy was made.") }
        guard !data.isEmpty else { throw nativeFailure("This picture can't be read from the library, so no copy was made.") }
        return try write(data, name: attachment.name, mimeType: attachment.mimeType, in: folder(environment))
    }
}

/// The apps a copy can open in.
@MainActor enum PictureApps {
    struct App: Identifiable, Equatable { let url: URL; let name: String; var id: String { url.path } }
    static let previewID = "com.apple.Preview"
    static func preview() -> App? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: previewID).map { App(url: $0, name: "Preview") }
    }
    /// The Mac's own list of apps that open this kind of picture, its default app first.
    /// Silkwire itself is left out.
    static func editors(for mimeType: String) -> [App] {
        let type = UTType(mimeType: mimeType) ?? .png
        let own = Bundle.main.bundleURL.standardizedFileURL
        let preferred = NSWorkspace.shared.urlForApplication(toOpen: type)
        var seen = Set<String>(), apps: [App] = []
        for url in ([preferred].compactMap { $0 } + NSWorkspace.shared.urlsForApplications(toOpen: type)) {
            let path = url.standardizedFileURL.path
            guard path != own.path, Bundle(url: url)?.bundleIdentifier?.hasPrefix("app.silkwire") != true, seen.insert(path).inserted else { continue }
            apps.append(App(url: url, name: FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")))
        }
        guard let first = apps.first else { return [] }
        return [first] + apps.dropFirst().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    /// Opens `copy` in `app`. A private test copy never starts another app: it records the
    /// request instead (`AgentTestPicture.opened`).
    static func open(_ copy: URL, in app: App, done: @escaping @MainActor (String?) -> Void) {
        if WorkspaceEnvironment.current.agentTest || opener != nil {
            (opener ?? { AgentTestPicture.opened.append(["copy": $0.path, "app": $1.name]) })(copy, app); done(nil); return
        }
        let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = true
        NSWorkspace.shared.open([copy], withApplicationAt: app.url, configuration: configuration) { _, error in
            Task { @MainActor in done(error?.localizedDescription) }
        }
    }
    /// Tests: replaces opening another app.
    static var opener: ((URL, App) -> Void)?
}

/// Holds the viewport and tells the canvas to redraw. One per open picture.
@MainActor final class PictureViewerModel: ObservableObject {
    @Published private(set) var viewport: PictureViewport?
    weak var canvas: PictureCanvasView?
    func start(pixels: CGSize, recordedScale: CGFloat?) {
        viewport = PictureViewport(pixels: pixels, recordedScale: recordedScale, view: canvas?.bounds.size ?? .zero)
        changed()
    }
    func change(_ edit: (inout PictureViewport) -> Void) {
        guard var value = viewport else { return }
        edit(&value)
        guard value != viewport else { return }
        viewport = value; changed()
    }
    private func changed() {
        guard let canvas else { return }
        canvas.needsDisplay = true
        canvas.window?.invalidateCursorRects(for: canvas)
    }
}

/// Draws the picture and turns pointer, trackpad, Magic Mouse, wheel and key input into
/// viewport changes. Nothing is in front of it, so every scroll event over the picture
/// lands here first.
final class PictureCanvasView: NSView {
    weak var model: PictureViewerModel?
    var image: CGImage? { didSet { needsDisplay = true } }
    /// Input this view has handled, for the private agent-test driver.
    private(set) var handled: [String: Int] = [:]
    private var dragFrom: NSPoint?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // This runs inside SwiftUI's layout, where publishing a change is not allowed: the model
        // takes the new size just after (draw() already uses it).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let size = self.bounds.size
            self.model?.change { $0.resize(to: size) }
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The keyboard starts on the picture, so arrows and the zoom keys work at once.
        if let window { DispatchQueue.main.async { [weak self] in if let self, self.window === window { window.makeFirstResponder(self) } } }
    }
    private var viewport: PictureViewport? { MainActor.assumeIsolated { model?.viewport } }
    private func change(_ name: String, _ edit: (inout PictureViewport) -> Void) {
        handled[name, default: 0] += 1
        MainActor.assumeIsolated { model?.change(edit) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, var viewport, let context = NSGraphicsContext.current?.cgContext else { return }
        viewport.resize(to: bounds.size)
        let backing = window?.backingScaleFactor ?? 2
        var rect = viewport.imageRect
        // Whole device pixels, so 100% and Screen size stay sharp.
        rect.origin = CGPoint(x: (rect.minX * backing).rounded() / backing, y: (rect.minY * backing).rounded() / backing)
        context.saveGState()
        context.interpolationQuality = viewport.zoom * backing >= 2 ? .none : .high
        context.translateBy(x: rect.minX, y: rect.maxY); context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    // MARK: Input

    override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let precise = event.hasPreciseScrollingDeltas
        let command = event.modifierFlags.contains(.command)
        change(command ? "zoomScroll" : precise ? "preciseScroll" : "wheelScroll") {
            $0.scroll(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, precise: precise, command: command, at: point)
        }
    }
    override func magnify(with event: NSEvent) { pinch(event.magnification, at: convert(event.locationInWindow, from: nil)) }
    /// Pinch, as `magnify(with:)` does it (the private driver calls this: AppKit has no way to
    /// make a gesture event).
    func pinch(_ magnification: CGFloat, at point: CGPoint) { change("pinch") { $0.pinch(magnification, at: point) } }
    override func smartMagnify(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        change("doubleTap") { $0.doubleClick(at: point) }
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2 { dragFrom = nil; change("doubleClick") { $0.doubleClick(at: point) }; return }
        dragFrom = point
        if viewport?.canPan == true { NSCursor.closedHand.set() }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let from = dragFrom else { return }
        let point = convert(event.locationInWindow, from: nil)
        dragFrom = point
        change("drag") { $0.pan(by: CGVector(dx: point.x - from.x, dy: point.y - from.y)) }
    }
    override func mouseUp(with event: NSEvent) {
        dragFrom = nil
        window?.invalidateCursorRects(for: self)
    }
    override func resetCursorRects() {
        if viewport?.canPan == true { addCursorRect(bounds, cursor: .openHand) }
    }
    /// ⌘+ / ⌘= zoom in, ⌘− zoom out, ⌘0 100% pixels, ⌘9 Fit. They work wherever the keyboard is
    /// in this window, so they never reach the room behind it.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let action = Self.zoomKey(event) else { return super.performKeyEquivalent(with: event) }
        change("key") { viewport in
            switch action {
            case "in": viewport.step(in: true)
            case "out": viewport.step(in: false)
            case "pixels": viewport.show(.pixels)
            default: viewport.show(.fit)
            }
        }
        return true
    }
    static func zoomKey(_ event: NSEvent) -> String? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function, .shift])
        guard event.type == .keyDown, flags == .command else { return nil }
        switch event.charactersIgnoringModifiers {
        case "=", "+": return "in"
        case "-", "_", "−": return "out"
        case "0": return "pixels"
        case "9": return "fit"
        default: return nil
        }
    }
    /// Arrow keys move the picture a little.
    override func keyDown(with event: NSEvent) {
        let step: CGFloat = 60
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        guard flags.isEmpty else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 123: change("arrow") { $0.pan(by: CGVector(dx: step, dy: 0)) }
        case 124: change("arrow") { $0.pan(by: CGVector(dx: -step, dy: 0)) }
        case 125: change("arrow") { $0.pan(by: CGVector(dx: 0, dy: -step)) }
        case 126: change("arrow") { $0.pan(by: CGVector(dx: 0, dy: step)) }
        default: super.keyDown(with: event)
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .image }
}

struct PictureCanvas: NSViewRepresentable {
    let image: CGImage
    let model: PictureViewerModel
    let label: String
    func makeNSView(context: Context) -> PictureCanvasView {
        let view = PictureCanvasView()
        view.model = model; model.canvas = view; view.image = image
        view.setAccessibilityLabel(label)
        AgentTestPicture.canvas = view
        return view
    }
    func updateNSView(_ view: PictureCanvasView, context: Context) {
        if view.image !== image { view.image = image }
        view.model = model; model.canvas = view
    }
}

/// An opened picture at full resolution, decoded only while this is shown.
struct FullPicture: View {
    let attachment: Attachment
    let done: () -> Void
    @State private var image: CGImage?
    @State private var failed = false
    @State private var editors: [PictureApps.App] = []
    @State private var preview: PictureApps.App?
    @State private var copyNote: String?
    @State private var copyFailed = false
    @State private var lastCopy: URL?
    @StateObject private var model = PictureViewerModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(attachment.name).font(.headline).lineLimit(1).truncationMode(.middle)
                if let viewport = model.viewport {
                    Text(sizeLine(viewport)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("Done", action: done).keyboardShortcut(.cancelAction)
            }
            Group {
                if let image {
                    PictureCanvas(image: image, model: model, label: "Picture: \(attachment.name)")
                        .background(SilkwireTheme.wash(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else if failed {
                    Text("This picture can't be read from the library.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let viewport = model.viewport { controls(viewport) }
            if let copyNote {
                HStack(spacing: 8) {
                    Text(copyNote).font(.caption).foregroundStyle(copyFailed ? Color.red : Color.secondary).lineLimit(2).textSelection(.enabled)
                    if let lastCopy, !copyFailed, !WorkspaceEnvironment.current.agentTest {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([lastCopy]) }.buttonStyle(.link).font(.caption)
                    }
                }
            }
        }
        // A sheet takes its content's minimum width whatever its ideal says (and the canvas has no
        // size of its own), so the viewer asks for an explicit size: most of the room's window.
        .padding().frame(width: sheetSize.width, height: sheetSize.height)
        .task {
            let opened = await PictureLoader.shared.opened(attachment)
            failed = opened == nil
            guard let opened else { return }
            image = opened.image
            model.start(pixels: CGSize(width: opened.image.width, height: opened.image.height), recordedScale: opened.recordedScale)
            AgentTestPicture.model = model
        }
        .onAppear {
            preview = PictureApps.preview()
            editors = PictureApps.editors(for: attachment.mimeType)
            if AgentTestPicture.probing { registerButtons() }
        }
        .accessibilityLabel("Picture: \(attachment.name)")
    }

    /// Most of the window the picture was opened from (read once, before the sheet is shown):
    /// up to 1400 × 1000 points, never less than 640 × 480.
    static func sheetSize(for window: NSWindow? = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible && $0.attachedSheet == nil }) -> CGSize {
        let area = window?.contentLayoutRect.size ?? NSScreen.main?.visibleFrame.size ?? CGSize(width: 1200, height: 860)
        return CGSize(width: max(640, min(1400, area.width - 80)), height: max(480, min(1000, area.height - 40)))
    }
    @State private var sheetSize = FullPicture.sheetSize()

    private func sizeLine(_ viewport: PictureViewport) -> String {
        var line = "\(Int(viewport.pixels.width)) × \(Int(viewport.pixels.height)) pixels"
        if let scale = viewport.recordedScale, let points = viewport.screenPoints {
            line += " · recorded at \(Self.scaleText(scale))× · \(Int(points.width)) × \(Int(points.height)) on screen"
        }
        return line
    }
    static func scaleText(_ scale: CGFloat) -> String {
        scale == scale.rounded() ? String(Int(scale)) : String(format: "%.2f", Double(scale)).replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
    }
    private static func label(_ size: PictureViewport.Size) -> String {
        switch size { case .fit: "Fit"; case .screen: "Screen size"; case .pixels: "100% pixels" }
    }
    private static func help(_ size: PictureViewport.Size, _ viewport: PictureViewport) -> String {
        switch size {
        case .fit: return "The whole picture in the window (⌘9)"
        case .pixels: return "One picture pixel per point (⌘0)"
        case .screen:
            let points = viewport.screenPoints.map { "\(Int($0.width)) × \(Int($0.height)) points" } ?? ""
            return "As big as it was on screen: \(points), the pixel size divided by the \(viewport.recordedScale.map { scaleText($0) } ?? "")× scale the file records"
        }
    }

    @ViewBuilder private func controls(_ viewport: PictureViewport) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(viewport.sizes, id: \.self) { size in
                    let selected = viewport.shows(size)
                    Button { model.change { $0.show(size) } } label: { Text(Self.label(size)).fontWeight(selected ? .semibold : .regular) }
                        .buttonStyle(.bordered).tint(selected ? SilkwireTheme.accent : nil)
                        .help(Self.help(size, viewport)).accessibilityAddTraits(selected ? .isSelected : [])
                        .agentTestProbe("control:" + Self.label(size))
                }
            }
            Divider().frame(height: 18)
            Button { model.change { $0.step(in: false) } } label: { Image(systemName: "minus") }
                .help("Zoom out (⌘−)").accessibilityLabel("Zoom out").agentTestProbe("control:Zoom out")
            Text("\(viewport.percent)%").font(.callout.monospacedDigit()).frame(minWidth: 48)
                .accessibilityLabel("Zoom \(viewport.percent) percent")
            Button { model.change { $0.step(in: true) } } label: { Image(systemName: "plus") }
                .help("Zoom in (⌘+)").accessibilityLabel("Zoom in").agentTestProbe("control:Zoom in")
            Spacer()
            Button("Open in Preview") { if let preview { openCopy(in: preview) } }
                .disabled(preview == nil).agentTestProbe("control:Open in Preview")
                .help("Opens an editable copy in Preview. The picture in this room is not changed.")
            Menu("Open With…") {
                ForEach(editors) { app in Button(app.name) { openCopy(in: app) } }
            }
            .fixedSize().disabled(editors.isEmpty)
            .help("Opens an editable copy in another app. The picture in this room is not changed.")
        }
        .controlSize(.small)
    }

    private func registerButtons() {
        var buttons: [String: () -> Void] = [:]
        for size in PictureViewport.Size.allCases { buttons[Self.label(size)] = { model.change { $0.show(size) } } }
        buttons["Zoom in"] = { model.change { $0.step(in: true) } }
        buttons["Zoom out"] = { model.change { $0.step(in: false) } }
        buttons["Open in Preview"] = { if let preview { openCopy(in: preview) } }
        buttons["Done"] = done
        AgentTestPicture.buttons = buttons
    }

    private func openCopy(in app: PictureApps.App) {
        do {
            let copy = try PictureCopies.copy(attachment)
            lastCopy = copy; copyFailed = false
            let shown = (copy.path as NSString).abbreviatingWithTildeInPath
            copyNote = "Opening a copy in \(app.name): \(shown)"
            PictureApps.open(copy, in: app) { error in
                if let error { copyFailed = true; copyNote = "The copy is at \(shown), but \(app.name) couldn't open it: \(error)" }
                else { copyNote = "Opened a copy in \(app.name): \(shown). Edits go to the copy; the picture here stays as it is." }
            }
        } catch { copyFailed = true; copyNote = error.localizedDescription }
    }
}

/// The private agent-test driver's view of the open picture (nothing else uses it).
@MainActor enum AgentTestPicture {
    static weak var canvas: PictureCanvasView?
    static weak var model: PictureViewerModel?
    static var opened: [[String: String]] = []
    static var handled: [String: Int] { canvas?.handled ?? [:] }
    /// Only a private agent-test copy draws probes (read once; the environment never changes).
    static let probing = WorkspaceEnvironment.current.agentTest
    /// Where each probed viewer control is drawn, by name ("control:<label>").
    static let probes = NSMapTable<NSString, NSView>(keyOptions: .copyIn, valueOptions: .weakMemory)
    /// The driver's fallback for opening a picture by name, when a click can't be placed: the
    /// thumbnail opens its viewer exactly as its own tap does.
    static let openRequests = PassthroughSubject<String, Never>()
    /// The open viewer's buttons by label, for the driver's fallback when a pointer click can't
    /// reach them (an offscreen copy is never the active app, so AppKit swallows a first click
    /// on a SwiftUI button). Each runs exactly what its button runs.
    static var buttons: [String: () -> Void] = [:]
}
extension View {
    @ViewBuilder func agentTestOpens(_ name: String, _ open: @escaping () -> Void) -> some View {
        if AgentTestPicture.probing { onReceive(AgentTestPicture.openRequests) { if $0 == name { open() } } } else { self }
    }
}

/// An empty view behind a viewer control, so the private driver can find where it is drawn and
/// click it there (SwiftUI's accessibility tree is not built in an offscreen copy). It never takes
/// clicks. Nothing outside a private agent-test copy draws it. (Behind a room's thumbnails such a
/// view was never made, so the driver opens a picture with `openRequests` instead.)
struct AgentTestPictureProbe: NSViewRepresentable {
    let name: String
    final class Probe: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
    func makeNSView(context: Context) -> NSView { let view = Probe(); AgentTestPicture.probes.setObject(view, forKey: name as NSString); return view }
    func updateNSView(_ view: NSView, context: Context) { AgentTestPicture.probes.setObject(view, forKey: name as NSString) }
}
extension View {
    @ViewBuilder func agentTestProbe(_ name: String) -> some View {
        if AgentTestPicture.probing { background(AgentTestPictureProbe(name: name)) } else { self }
    }
}
