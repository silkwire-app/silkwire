import AppKit
import SwiftUI

// Ari, small, on a fine wire across the sidebar, with the word mark at its usual size beneath (Jason).
// She rests most of the time and now and then walks somewhere along the wire, a little or a long way.
// With Reduce Motion on she keeps one random spot for as long as the app is open.
// The timing and the rules live here in AriStroll, with no SwiftUI, so they can be tested.

final class AriStroll {
    static let minimumRest = 45.0, maximumRest = 180.0
    static let fewestStrides = 3.0, mostStrides = 14.0
    /// Near either end she always turns back toward the middle.
    static let endZone = 0.18
    /// 0 is the left end of her travel and 1 the right.
    private(set) var position: Double
    private(set) var heading: Double = 1
    /// Now and then she moonwalks, for fun (Jason: "only occasionally").
    static let moonwalkOdds = 8
    private(set) var moonwalking = false
    /// Her artwork faces left, so she is mirrored to walk right, and the other way to moonwalk.
    var mirrored: Bool { (heading > 0) != moonwalking }
    private var lastDistance: Double?

    init<R: RandomNumberGenerator>(using generator: inout R) { position = Double.random(in: 0.08...0.92, using: &generator) }
    convenience init() { var system = SystemRandomNumberGenerator(); self.init(using: &system) }

    static func rest<R: RandomNumberGenerator>(using generator: inout R) -> Double { Double.random(in: minimumRest...maximumRest, using: &generator) }
    static func strides<R: RandomNumberGenerator>(using generator: inout R) -> Double { Double.random(in: fewestStrides...mostStrides, using: &generator) }

    /// Chooses which way the next walk goes.
    func turn<R: RandomNumberGenerator>(using generator: inout R) {
        if position < Self.endZone { heading = 1 } else if position > 1 - Self.endZone { heading = -1 } else { heading = Bool.random(using: &generator) ? 1 : -1 }
        moonwalking = Int.random(in: 0..<Self.moonwalkOdds, using: &generator) == 0
        lastDistance = nil
    }
    /// Moves her as far as her feet have walked, so they never slide. Returns true when she reaches an end.
    @discardableResult func follow(distance: Double, scale: Double, travel: Double) -> Bool {
        defer { lastDistance = distance }
        guard let last = lastDistance, travel > 0 else { return false }
        let moved = abs(distance - last) * scale / travel
        guard moved > 0 else { return false }
        position = min(1, max(0, position + heading * moved))
        return position == 0 || position == 1
    }
}

struct AriOnWire: View {
    var reduceMotion: Bool
    var ariWidth: CGFloat = AriSidebar.ariWidth
    /// Fixed finish for previews; nil follows the colour scheme.
    var finish: AriWalkModel.Finish?
    @State private var stroll = AriStroll()

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var walker = AriWalker()
    @State private var animating = false

    private var still: Bool { reduceMotion || systemReduceMotion }
    private var resolvedFinish: AriWalkModel.Finish { finish ?? AriWalkModel.sidebarFinish(isDark: colorScheme == .dark, phosphor: AppearanceFollow.shared.darkChoice == .phosphor) }

    var body: some View {
        let finish = resolvedFinish, violet = finish == .grey || finish.midnightLit, ariWidth = self.ariWidth
        let mark = AriMarkLayout(kind: .strand, finish: finish, violet: violet, small: true)
        let wordLayout = AriMarkLayout(kind: .stackedQuiet, finish: finish, violet: violet, small: true)
        let walker = self.walker, stroll = self.stroll, still = self.still
        TimelineView(.animation(minimumInterval: nil, paused: !animating)) { timeline in
            Canvas { context, size in
                walker.cadence = AriSidebar.strollCadence
                walker.advance(to: timeline.date.timeIntervalSinceReferenceDate, model: mark.model, reduceMotion: still)
                let scale = ariWidth / (mark.model.right - mark.model.left)
                if stroll.follow(distance: walker.dist, scale: scale, travel: size.width - ariWidth) { walker.stopAll() }
                let wireY = -mark.viewBox.minY * scale
                Self.drawWire(mark, width: size.width, y: wireY, into: &context)
                let drawn = CGSize(width: mark.viewBox.width * scale, height: mark.viewBox.height * scale)
                var ari = context
                ari.translateBy(x: ariWidth / 2 + (size.width - ariWidth) * stroll.position, y: 0)
                if stroll.mirrored { ari.scaleBy(x: -1, y: 1) }
                ari.translateBy(x: -drawn.width / 2, y: 0)
                AriRenderer.draw(mark, walker: walker, glint: false, into: &ari, size: drawn, strand: false)
                Self.drawWord(wordLayout, width: size.width, baseline: size.height - 2, into: &context)
            }
        }
        .frame(height: AriSidebar.headerHeight(ariWidth: ariWidth, mark: mark))
        .contentShape(Rectangle())
        .onHover { inside in hover(inside) }
        .task(id: still) { await strollLoop() }
        .task(id: animating) {
            // Her timeline pauses once she settles, so a resting sidebar costs nothing.
            guard animating else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                if walker.isSettled(at: Date.timeIntervalSinceReferenceDate) { animating = false; return }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Silkwire")
        .accessibilityAddTraits(.isImage)
    }

    /// Jason's Easter egg: hover and she walks; move away and she takes a few more steps, then stops.
    private func hover(_ inside: Bool) {
        guard !still else { return }
        let now = Date.timeIntervalSinceReferenceDate
        if inside {
            if walker.isSettled(at: now) { var generator = SystemRandomNumberGenerator(); stroll.turn(using: &generator) }
            walker.hover(true, now: now)
            animating = true
        } else {
            walker.hover(false, now: now)
            walker.walk(cycles: AriSidebar.hoverFinishStrides, now: now)
        }
    }
    private func strollLoop() async {
        guard !still else { walker.stopAll(); animating = false; return }
        var generator = SystemRandomNumberGenerator()
        var pause = AriSidebar.introDelay, strides = AriSidebar.introStrides
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(pause))
            guard !Task.isCancelled else { return }
            pause = AriStroll.rest(using: &generator)
            guard NSApplication.shared.isActive, walker.isSettled(at: Date.timeIntervalSinceReferenceDate) else { continue }
            stroll.turn(using: &generator)
            walker.walk(cycles: strides, now: Date.timeIntervalSinceReferenceDate)
            animating = true
            strides = AriStroll.strides(using: &generator)
        }
    }

    private static func drawWire(_ mark: AriMarkLayout, width: CGFloat, y: CGFloat, into context: inout GraphicsContext) {
        let thickness = AriSidebar.wireThickness
        context.fill(Path(CGRect(x: 0, y: y - thickness / 2, width: width, height: thickness)),
                     with: .linearGradient(AriRenderer.gradient(mark.strandStops), startPoint: CGPoint(x: 0, y: y), endPoint: CGPoint(x: width, y: y)))
    }
    /// The word mark at exactly the size it has in the stacked mark at this width.
    private static func drawWord(_ layout: AriMarkLayout, width: CGFloat, baseline: CGFloat, into context: inout GraphicsContext) {
        guard let word = layout.word, layout.viewBox.width > 0 else { return }
        let scale = word.scale * width / layout.viewBox.width
        let bounds = AriWordmark.bounds
        var c = context
        c.translateBy(x: width / 2 - (bounds.minX + bounds.maxX) / 2 * scale, y: baseline)
        c.scaleBy(x: scale, y: scale)
        c.opacity = word.opacity
        c.fill(AriRenderer.wordPath, with: .color(AriRenderer.color(word.hex, 1)))
    }
}

extension AriSidebar {
    /// Jason: smaller than the old mark, on a thinner wire. Word mark unchanged.
    static let ariWidth: CGFloat = 76
    static let wireThickness: CGFloat = 0.5
    /// Seconds a stride: slower than the old walk, so she never pulls the eye.
    static let strollCadence = 1.5
    static let wordGap: CGFloat = 5
    static let hoverFinishStrides = 2.0
    static let wordHeight: CGFloat = 16
    static func headerHeight(ariWidth: CGFloat, mark: AriMarkLayout) -> CGFloat {
        let scale = ariWidth / (mark.model.right - mark.model.left)
        return -mark.viewBox.minY * scale + wordGap + wordHeight
    }
}

/// Ari alone at the top of the sidebar, on the divider line (sidebar fix 1, Dec 3). No word mark and
/// no wire of her own: the line is the room header's divider, continued across the sidebar at the
/// same height by the caller. Her feet rest on the centre of that 1 pt line, `lineY` points down.
/// Sidebar fix 2 (Jason, Dec 4): she walks along it (AriDividerStroll): random distances, short
/// pauses, turning in place before she walks back (instantly, as in 7834c6b: Ari turn fix, Dec 3),
/// always facing the way she goes, and always inside the sidebar with a margin. With Reduce Motion on (the app's setting or the Mac's) she stands still,
/// centred, facing as drawn.
struct AriOnDivider: View {
    var lineY: CGFloat
    var reduceMotion = false
    var ariWidth: CGFloat = AriSidebar.ariWidth
    /// Fixed finish for pictures; nil follows the colour scheme, as on the wire.
    var finish: AriWalkModel.Finish?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var walker = AriWalker()
    @State private var stroll = AriDividerStroll(now: Date.timeIntervalSinceReferenceDate)
    @State private var animating = false

    private var still: Bool { reduceMotion || systemReduceMotion }

    var body: some View {
        let finish = self.finish ?? AriWalkModel.sidebarFinish(isDark: colorScheme == .dark, phosphor: AppearanceFollow.shared.darkChoice == .phosphor)
        let mark = AriMarkLayout(kind: .strand, finish: finish, violet: finish == .grey || finish.midnightLit, small: true)
        let walker = self.walker, stroll = self.stroll, still = self.still, lineY = self.lineY, ariWidth = self.ariWidth
        let placement = AriSidebar.dividerPlacement(width: 0, lineY: lineY, ariWidth: ariWidth, mark: mark)
        // Her clock runs only while she turns or walks; resting, the sidebar costs nothing.
        TimelineView(.animation(minimumInterval: nil, paused: still || !animating)) { timeline in
            Canvas { context, size in
                let now = timeline.date.timeIntervalSinceReferenceDate
                walker.cadence = AriSidebar.strollCadence
                walker.advance(to: now, model: mark.model, reduceMotion: still)
                let place: CGRect, facing: Double
                if still {
                    place = AriSidebar.dividerPlacement(width: size.width, lineY: lineY, ariWidth: ariWidth, mark: mark); facing = -1
                } else {
                    let scale = Double(ariWidth / (mark.model.right - mark.model.left))
                    var generator = SystemRandomNumberGenerator()
                    stroll.step(now: now, walker: walker, model: mark.model, scale: scale,
                                travel: Double(AriSidebar.strollTravel(width: size.width, ariWidth: ariWidth, mark: mark)), using: &generator)
                    place = AriSidebar.strollPlacement(width: size.width, lineY: lineY, position: stroll.position, ariWidth: ariWidth, mark: mark)
                    facing = stroll.heading
                }
                #if SILKWIRE_TEST_HARNESS
                AriDividerStroll.trace?(.init(time: now, width: size.width, frame: place, position: stroll.position, facing: facing, still: still))
                #endif
                var ari = context
                // Her artwork faces left; mirrored about her own middle to face right, whole, the way
                // 7834c6b turns her on the wire (Ari turn fix, Jason, Dec 3). No squeeze in between.
                ari.translateBy(x: place.midX, y: place.minY)
                if facing > 0 { ari.scaleBy(x: -1, y: 1) }
                ari.translateBy(x: -place.width / 2, y: 0)
                AriRenderer.draw(mark, walker: walker, glint: false, into: &ari, size: place.size, strand: false)
            }
        }
        .frame(height: lineY + max(0, placement.maxY - lineY))
        .allowsHitTesting(false)
        .task(id: still) { await strollLoop() }
        .accessibilityElement()
        .accessibilityLabel("Silkwire")
        .accessibilityAddTraits(.isImage)
    }

    /// Wakes her for each walk once her rest is over (only while the app is in front), and lets her
    /// clock pause once she has settled.
    private func strollLoop() async {
        guard !still else { walker.stopAll(); animating = false; return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let now = Date.timeIntervalSinceReferenceDate
            if stroll.isResting {
                if stroll.restIsOver(at: now) && AriDividerStroll.appIsActive { stroll.wake(); animating = true }
                else if walker.isSettled(at: now) { animating = false }
            } else { animating = true }
        }
    }
}

extension AriDividerStroll {
    static var appIsActive: Bool {
        #if SILKWIRE_TEST_HARNESS
        if walksWhileInactive { return true }
        #endif
        return NSApplication.shared.isActive
    }
    #if SILKWIRE_TEST_HARNESS
    /// Tests only: one drawn frame.
    struct Sample { let time: Double, width: CGFloat, frame: CGRect, position: Double, facing: Double, still: Bool }
    static var trace: ((Sample) -> Void)?
    static var walksWhileInactive = false
    #endif
}

extension AriSidebar {
    /// The divider Ari sits on: the room header's own line (1 pt, SilkwireTheme.line).
    static let dividerThickness: CGFloat = 1
    /// Where Ari is drawn in a view `width` wide: centred, the point where her feet meet the strand
    /// on the centre of the line `lineY` down. The rect is her whole drawing (strand not drawn).
    static func dividerPlacement(width: CGFloat, lineY: CGFloat, ariWidth: CGFloat = ariWidth, mark: AriMarkLayout) -> CGRect {
        let scale = ariWidth / (mark.model.right - mark.model.left)
        let size = CGSize(width: mark.viewBox.width * scale, height: mark.viewBox.height * scale)
        let feet = -mark.viewBox.minY * scale     // the strand's y within her drawing
        return CGRect(x: (width - size.width) / 2, y: lineY - dividerThickness / 2 - feet, width: size.width, height: size.height)
    }
    /// Height Ari needs above her feet, so the band above the line is never shorter than she is.
    static func heightAboveDivider(ariWidth: CGFloat = ariWidth, mark: AriMarkLayout) -> CGFloat {
        let scale = ariWidth / (mark.model.right - mark.model.left)
        return CGFloat(mark.strandY - mark.model.top) * scale + dividerThickness
    }
}
