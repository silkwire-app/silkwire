import Foundation

// Sidebar fix 2 (Jason, Dec 4): Ari walks along the divider line at the top of the sidebar. Seen
// edge-on, the web is one wire, and that wire is the divider. She walks a random distance, pauses a
// little, and walks again. She always faces the way she's going: to go back she turns first, in place,
// and only then walks. She never moonwalks. Ari turn fix (Jason, Dec 3): her turn is 7834c6b's: no
// time at all, a mirror image of her, whole, on the frame her walk back starts. She stays inside the
// sidebar with a small margin at every width, including when the sidebar is resized while she walks. With Reduce Motion on she stands still,
// centred (AriOnDivider handles that).
//
// The rules live here with no SwiftUI, so tests can drive them with their own clock.

final class AriDividerStroll {
    enum Phase: Equatable {
        /// Still, until `until`. `ready` once the view has allowed the next walk.
        case resting(until: Double)
        /// The view allowed a walk: the next frame chooses it (and turns her, if it goes back).
        case ready
        /// Walking (and then settling) the way she faces. Her feet move her.
        case walking
    }

    /// Short pauses between walks (Jason: "short pauses").
    static let restRange = 2.5...7.0
    /// The first walk starts soon after the sidebar appears.
    static let firstRest = 2.0
    /// Seconds to turn round in place: none, as in 7834c6b (Jason, Dec 3: the build he runs "is much
    /// faster and looks right"). There, `AriStroll.turn` changed her heading and the next frame drew her
    /// mirrored about her own middle at full width (`scaleBy(x: -1, y: 1)`), with nothing in between.
    static let turnDuration = 0.0
    /// Space kept between her and either edge of the sidebar, in points.
    static let margin: Double = 10
    /// The shortest walk, as a share of the space she can cross, and in points.
    static let shortestShare = 0.12, shortestPoints = 18.0

    /// 0 is the left end of the space she can cross and 1 the right. She starts in the middle.
    private(set) var position = 0.5
    /// The way she faces: -1 left (her artwork as drawn) or +1 right.
    private(set) var heading = -1.0
    private(set) var phase: Phase
    /// Every walk so far: where it began and ended (0...1), and which way she faced.
    private(set) var walks: [(from: Double, to: Double, heading: Double)] = []
    /// When she turned round, each time.
    private(set) var turns: [Double] = []
    private var lastDistance: Double?
    private var walkStart = 0.5

    init(now: Double) { phase = .resting(until: now + Self.firstRest) }

    #if SILKWIRE_TEST_HARNESS
    /// Tests only: the next walks, as signed shares of her travel (+ right, - left), used in order
    /// in place of random ones; and a fixed rest.
    static var plannedWalks: [Double] = []
    static var plannedRest: Double?
    #endif

    var isResting: Bool { if case .resting = phase { return true }; return false }
    func restIsOver(at now: Double) -> Bool { if case .resting(let until) = phase { return now >= until }; return false }
    /// The view allows the next walk (its app is active and her rest is over).
    func wake() { if isResting { phase = .ready } }

    static func rest<R: RandomNumberGenerator>(using generator: inout R) -> Double {
        #if SILKWIRE_TEST_HARNESS
        if let plannedRest { return plannedRest }
        #endif
        return Double.random(in: restRange, using: &generator)
    }

    /// Points a full stride carries her at this size.
    static func strideLength(model: AriWalkModel, scale: Double) -> Double { model.groundAt(pace: 0) * scale }

    /// One frame. `travel` is the room she can cross now in points (it changes when the sidebar is
    /// resized); `scale` turns her model's units into points. Starts, turns and ends her walks on `walker`.
    func step<R: RandomNumberGenerator>(now: Double, walker: AriWalker, model: AriWalkModel, scale: Double, travel: Double, using generator: inout R) {
        switch phase {
        case .resting:
            lastDistance = walker.dist
        case .ready:
            lastDistance = walker.dist
            choose(now: now, walker: walker, model: model, scale: scale, travel: travel, using: &generator)
        case .walking:
            let reachedEnd = follow(distance: walker.dist, scale: scale, travel: travel)
            if reachedEnd { walker.stopAll() }
            if walker.isSettled(at: now) {
                walks.append((walkStart, position, heading))
                phase = .resting(until: now + Self.rest(using: &generator))
            }
        }
    }

    private var pendingStrides = 0.0

    /// Chooses the next walk: which way, and how far.
    private func choose<R: RandomNumberGenerator>(now: Double, walker: AriWalker, model: AriWalkModel, scale: Double, travel: Double, using generator: inout R) {
        let stride = Self.strideLength(model: model, scale: scale)
        guard travel > 1, stride > 0 else { phase = .resting(until: now + Self.rest(using: &generator)); return }
        let shortest = min(0.5, max(Self.shortestShare, Self.shortestPoints / travel))
        func room(_ way: Double) -> Double { way > 0 ? 1 - position : position }
        var way: Double = Bool.random(using: &generator) ? 1 : -1
        var share: Double?
        #if SILKWIRE_TEST_HARNESS
        if !Self.plannedWalks.isEmpty { let planned = Self.plannedWalks.removeFirst(); way = planned < 0 ? -1 : 1; share = min(abs(planned), room(way)) }
        #endif
        if share == nil {
            if room(way) < shortest { way = -way }
            guard room(way) >= shortest else { phase = .resting(until: now + Self.rest(using: &generator)); return }
            // Her start and stop take a little ground of their own, so leave a little room at the end.
            share = Double.random(in: shortest...max(shortest, room(way) - 0.02), using: &generator)
        }
        pendingStrides = max(0.5, share! * travel / stride)
        // To go back she turns first: this frame draws her facing the new way where she stands. Her
        // walk starts now, so her first step lands on a later frame, already facing it.
        if way != heading { heading = way; turns.append(now) }
        begin(strides: pendingStrides, walker: walker, now: now)
    }

    private func begin(strides: Double, walker: AriWalker, now: Double) {
        phase = .walking
        walkStart = position
        lastDistance = walker.dist
        pendingStrides = strides
        walker.walk(cycles: strides, now: now)
    }

    /// Moves her as far as her feet have walked, the way she faces, so they never slide and she never
    /// moonwalks. Returns true when she reaches an end of her travel.
    private func follow(distance: Double, scale: Double, travel: Double) -> Bool {
        defer { lastDistance = distance }
        guard let last = lastDistance, travel > 0 else { return false }
        let moved = abs(distance - last) * scale / travel
        guard moved > 0 else { return false }
        position = min(1, max(0, position + heading * moved))
        return position == 0 || position == 1
    }
}

extension AriSidebar {
    /// Empty space at each side of her drawing, outside her legs (the smaller of the two, so mirrored
    /// she still fits), in points.
    static func strollInset(ariWidth: CGFloat = ariWidth, mark: AriMarkLayout) -> CGFloat {
        let scale = ariWidth / (mark.model.right - mark.model.left)
        let left = (mark.model.left - mark.viewBox.minX) * scale, right = (mark.viewBox.maxX - mark.model.right) * scale
        return max(0, min(left, right))
    }
    /// The room she can cross in a sidebar `width` points wide: its width less her (legs to legs) and
    /// a margin at each side. Never negative.
    static func strollTravel(width: CGFloat, ariWidth: CGFloat = ariWidth, mark: AriMarkLayout) -> CGFloat {
        let scale = ariWidth / (mark.model.right - mark.model.left)
        let body = mark.viewBox.width * scale - 2 * strollInset(ariWidth: ariWidth, mark: mark)
        return max(0, width - 2 * CGFloat(AriDividerStroll.margin) - body)
    }
    /// Where her drawing goes at `position` (0...1) along the divider, feet on the line. At 0.5, and
    /// whenever there's no room to walk, she's centred: the same place as `dividerPlacement`.
    static func strollPlacement(width: CGFloat, lineY: CGFloat, position: Double, ariWidth: CGFloat = ariWidth, mark: AriMarkLayout) -> CGRect {
        let centred = dividerPlacement(width: width, lineY: lineY, ariWidth: ariWidth, mark: mark)
        let travel = strollTravel(width: width, ariWidth: ariWidth, mark: mark)
        guard travel > 0 else { return centred }
        let x = CGFloat(AriDividerStroll.margin) - strollInset(ariWidth: ariWidth, mark: mark) + travel * CGFloat(min(1, max(0, position)))
        return CGRect(x: x, y: centred.minY, width: centred.width, height: centred.height)
    }
}
