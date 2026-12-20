import AppKit
import ObjectiveC.runtime

/// A private agent-test copy can run with every one of its windows kept off every screen, so
/// a check never shows a window, takes the keyboard or comes to the front while Jason works.
///
/// Only a private agent-test bundle whose own Info.plist asks for it (Scripts/agent-test.py
/// launch --offscreen) turns this on, before any window exists. From then on, in this process:
/// - every window is parked far outside the union of all displays, whatever sets its frame
///   (SwiftUI, a resize, a sheet, a saved frame), and the system's pull back onto a screen
///   (constrainFrameRect) is refused;
/// - every window is fully transparent and ignores the pointer, belt and braces should a
///   display ever reach the parked place;
/// - the app is an accessory (no Dock icon, no menu bar) and every request to activate it is
///   dropped, so it never becomes the active app.
/// The window still exists and draws, so the controller can lay it out, send it its own
/// events and capture it (cacheDisplay), exactly as before. Nothing here runs in any other build.
@MainActor enum AgentTestOffscreen {
    /// Set in the private copy's Info.plist by the launcher.
    static let runKey = "SilkwireAgentTestOffscreen"
    private(set) static var active = false
    private(set) static var parked = NSPoint(x: -14000, y: -14000)
    static var requested: Bool {
        #if SILKWIRE_UPDATER_TEST && SILKWIRE_OFFSCREEN_REHEARSAL
        // A Sparkle relaunch does not inherit the initiating process's environment.
        return true
        #else
        if WorkspaceEnvironment.current.agentTest && (Bundle.main.object(forInfoDictionaryKey: runKey) as? Bool) == true { return true }
        #if SILKWIRE_TESTING
        // The verification bundle (its own synthetic library, never Jason's) can ask for the same
        // per run: Scripts/verify.swift --offscreen sets this before launch.
        if Bundle.main.bundleIdentifier == "app.silkwire.verification", ProcessInfo.processInfo.environment["SILKWIRE_VERIFICATION_OFFSCREEN"] == "1" { return true }
        #endif
        return false
        #endif
    }

    /// Installs the window and activation rules. False means it could not, and the caller
    /// must stop before any window is made.
    static func install() -> Bool {
        guard !active else { return true }
        let app = NSApplication.shared
        let screens = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
        let union = screens.isNull ? NSRect(x: 0, y: 0, width: 10000, height: 10000) : screens
        // Well clear of every display (a window here is at most 3000 points wide or tall, and the
        // first real run saw an opening animation slide one about 2300 points before it was parked
        // again), and inside the ±20000-point range the private COMPUTER clicks accept.
        parked = NSPoint(x: union.minX - 14000, y: union.minY - 14000)
        let window: [(Selector, Selector)] = [
            (#selector(NSWindow.order(_:relativeTo:)), #selector(NSWindow.silkwireOffscreen_order(_:relativeTo:))),
            (#selector(NSWindow.orderFront(_:)), #selector(NSWindow.silkwireOffscreen_orderFront(_:))),
            (#selector(NSWindow.orderFrontRegardless), #selector(NSWindow.silkwireOffscreen_orderFrontRegardless)),
            (#selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.silkwireOffscreen_makeKeyAndOrderFront(_:))),
            (#selector(NSWindow.setFrame(_:display:)), #selector(NSWindow.silkwireOffscreen_setFrame(_:display:))),
            (#selector(NSWindow.setFrame(_:display:animate:)), #selector(NSWindow.silkwireOffscreen_setFrame(_:display:animate:))),
            (#selector(NSWindow.setFrameOrigin(_:)), #selector(NSWindow.silkwireOffscreen_setFrameOrigin(_:))),
            (#selector(NSWindow.setFrameTopLeftPoint(_:)), #selector(NSWindow.silkwireOffscreen_setFrameTopLeftPoint(_:))),
            (#selector(NSWindow.constrainFrameRect(_:to:)), #selector(NSWindow.silkwireOffscreen_constrainFrameRect(_:to:))),
            (#selector(setter: NSWindow.alphaValue), #selector(NSWindow.silkwireOffscreen_setAlphaValue(_:))),
        ]
        let application: [(Selector, Selector)] = [
            (#selector(NSApplication.activate(ignoringOtherApps:)), #selector(NSApplication.silkwireOffscreen_activate(ignoringOtherApps:))),
            (#selector(NSApplication.activate as (NSApplication) -> () -> Void), #selector(NSApplication.silkwireOffscreen_activateNow)),
        ]
        // All or nothing: check every method exists before exchanging any.
        let all = window.map { (NSWindow.self as AnyClass, $0.0, $0.1) } + application.map { (NSApplication.self as AnyClass, $0.0, $0.1) }
        let methods = all.map { (class_getInstanceMethod($0.0, $0.1), class_getInstanceMethod($0.0, $0.2)) }
        guard methods.allSatisfy({ $0.0 != nil && $0.1 != nil }) else { return false }
        let replacements = methods.map { method_getImplementation($0.1!) }
        for (original, replacement) in methods { method_exchangeImplementations(original!, replacement!) }
        // Confirm each exchange took: the public selector now runs the replacement's code.
        for (index, (cls, selector, _)) in all.enumerated() as EnumeratedSequence<[(AnyClass, Selector, Selector)]> {
            guard let now = class_getInstanceMethod(cls, selector), method_getImplementation(now) == replacements[index] else { return false }
        }
        active = true
        app.setActivationPolicy(.accessory)
        return true
    }

    /// Off every screen, invisible and deaf to the pointer.
    static func park(_ window: NSWindow) {
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior.insert([.transient, .ignoresCycle])
        window.alphaValue = 0
        if window.frame.origin != parked { window.setFrameOrigin(parked) }
    }
}

extension NSWindow {
    // After the exchange each silkwireOffscreen_ name runs AppKit's original code, so calling
    // it from inside its own replacement is the call through to AppKit, not recursion.
    @objc dynamic func silkwireOffscreen_order(_ place: NSWindow.OrderingMode, relativeTo other: Int) {
        if place != .out { AgentTestOffscreen.park(self) }
        silkwireOffscreen_order(place, relativeTo: other)
        if place != .out { AgentTestOffscreen.park(self) }
    }
    @objc dynamic func silkwireOffscreen_orderFront(_ sender: Any?) {
        AgentTestOffscreen.park(self); silkwireOffscreen_orderFront(sender); AgentTestOffscreen.park(self)
    }
    @objc dynamic func silkwireOffscreen_orderFrontRegardless() {
        AgentTestOffscreen.park(self); silkwireOffscreen_orderFrontRegardless(); AgentTestOffscreen.park(self)
    }
    @objc dynamic func silkwireOffscreen_makeKeyAndOrderFront(_ sender: Any?) {
        AgentTestOffscreen.park(self); silkwireOffscreen_makeKeyAndOrderFront(sender); AgentTestOffscreen.park(self)
    }
    @objc dynamic func silkwireOffscreen_setFrame(_ rect: NSRect, display: Bool) {
        silkwireOffscreen_setFrame(NSRect(origin: AgentTestOffscreen.parked, size: rect.size), display: display)
    }
    @objc dynamic func silkwireOffscreen_setFrame(_ rect: NSRect, display: Bool, animate: Bool) {
        silkwireOffscreen_setFrame(NSRect(origin: AgentTestOffscreen.parked, size: rect.size), display: display, animate: false)
    }
    @objc dynamic func silkwireOffscreen_setFrameOrigin(_ point: NSPoint) {
        silkwireOffscreen_setFrameOrigin(AgentTestOffscreen.parked)
    }
    @objc dynamic func silkwireOffscreen_setFrameTopLeftPoint(_ point: NSPoint) {
        silkwireOffscreen_setFrameOrigin(AgentTestOffscreen.parked)
    }
    @objc dynamic func silkwireOffscreen_constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect {
        NSRect(origin: AgentTestOffscreen.parked, size: rect.size)
    }
    @objc dynamic func silkwireOffscreen_setAlphaValue(_ value: CGFloat) { silkwireOffscreen_setAlphaValue(0) }
}

extension NSApplication {
    @objc dynamic func silkwireOffscreen_activate(ignoringOtherApps flag: Bool) {}
    @objc dynamic func silkwireOffscreen_activateNow() {}
}
