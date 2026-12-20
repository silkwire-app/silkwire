import Foundation
import SwiftUI
import AppKit

// Synthetic paint/geometry tests and frozen offscreen renders. No app library or providers.
@main struct AriMidnightTests {
    @MainActor static func main() throws {
        var count = 0
        func check(_ value: @autoclosure () -> Bool, _ label: String) {
            guard value() else { fatalError("FAIL: \(label)") }
            count += 1; print("PASS: \(label)")
        }
        func sameStops(_ stops: [AriWalkModel.Stop], _ hex: [String], _ alpha: [Double]? = nil) -> Bool {
            stops.map(\.hex) == hex && (alpha == nil || stops.map(\.alpha) == alpha!)
        }
        check(AriWalkModel.sidebarFinish(isDark: true) == .midnight, "dark sidebar selects Midnight")
        check(AriWalkModel.sidebarFinish(isDark: false) == .graphite, "Parchment retains graphite")
        let m = AriWalkModel(finish: .midnight, violet: false, legW: 1.6)
        let g = AriWalkModel(finish: .graphite, violet: false, legW: 1.6)
        check(!m.light && m.legDarkStops == nil, "Midnight is black material, not the old grey clip treatment")
        check(sameStops(m.legStops, ["#6e707b", "#44454e", "#2e2e37", "#352c5e", "#7a62c8"]), "leg base matches supplied specification even with violet false")
        check(sameStops(m.ballStops, ["#d4d6e0", "#8a8c98", "#2b2b33", "#1c1c23", "#352b66", "#8d6bff"]), "body cap, black core and violet underside match specification")
        check(m.ballStops.map(\.location) == [0, 0.16, 0.34, 0.58, 0.8, 1], "body stop positions match specification")
        check(sameStops(AriWalkModel.cylinderStops, ["#ffffff", "#ffffff", "#ffffff", "#000000", "#000000", "#000000"], [0.06, 0.66, 0.16, 0.08, 0.4, 0.64]), "cylinder light and shadow strengths match specification")
        check(AriWalkModel.midnightRim.last?.hex == "#d5cdff" && AriWalkModel.midnightRim.last?.alpha == 0.16, "body rim is faint violet-white, not black")
        check(AriWalkModel.midnightSpec.map(\.alpha) == [0.88, 0.32, 0], "Midnight body highlight strengths match specification")
        check(m.rest.allSatisfy { m.opacity($0.key) == 1 }, "all Midnight legs and palps stay opaque")
        check(g.rest.contains { g.opacity($0.key) < 1 }, "Parchment still uses its original depth fade")
        let layout = AriMarkLayout(kind: .stackedQuiet, finish: .midnight, violet: true, small: true)
        let parchment = AriMarkLayout(kind: .stackedQuiet, finish: .graphite, violet: false, small: true)
        check(layout.strandStops.map(\.hex) == ["#8e909b", "#8e909b", "#b4b6c0", "#b4b6c0", "#8e909b", "#8e909b"], "Midnight wire is quieter than Ari")
        check(layout.word?.hex == "#dcdbe3" && layout.word?.opacity == 0.78, "quiet wordmark retains layout and uses Midnight ink")
        check(parchment.word?.hex == "#22232b" && parchment.word?.opacity == 0.78, "Parchment lettering remains unchanged")
        check(layout.viewBox == parchment.viewBox && layout.strandWidth == parchment.strandWidth, "paint changes never alter layout bounds or wire width")
        func geometry(_ a: [AriWalkModel.Piece], _ b: [AriWalkModel.Piece]) -> Bool {
            a.count == b.count && zip(a,b).allSatisfy { x,y in
                x.key == y.key && x.kind == y.kind && x.z == y.z && x.polygons == y.polygons && x.center == y.center && x.rx == y.rx && x.ry == y.ry && x.tip == y.tip && x.lifted == y.lifted
            }
        }
        for pace in [0.0, 1.0] {
            var valid = true, segments = true, joints = true
            for step in 0..<60 {
                let phase = Double(step) / 60
                let pose = m.pose(phase: phase, amplitude: 1, pace: pace)
                valid = valid && geometry(pose, g.pose(phase: phase, amplitude: 1, pace: pace))
                let legs = pose.filter { $0.kind == .leg }
                segments = segments && legs.flatMap(\.polygons).filter { AriWalkModel.cylinderAxis($0) != nil }.count == 24
                joints = joints && legs.flatMap(\.polygons).filter { AriWalkModel.jointLight($0) != nil }.count == 16
                for poly in legs.flatMap(\.polygons).filter({ $0.count == 4 }) {
                    guard let axis = AriWalkModel.cylinderAxis(poly) else { segments = false; continue }
                    let dx = axis.lit.x - axis.shadow.x, dy = axis.lit.y - axis.shadow.y
                    let ax = (poly[1].x + poly[2].x - poly[0].x - poly[3].x) / 2
                    let ay = (poly[1].y + poly[2].y - poly[0].y - poly[3].y) / 2
                    segments = segments && abs(dx * ax + dy * ay) < 1e-7 && dx * -0.28 - dy >= -1e-9
                }
            }
            check(valid, "all walking geometry remains identical to Parchment at pace \(pace)")
            check(segments, "all 24 posed leg cylinders stay perpendicular and face the light at pace \(pace)")
            check(joints, "all 16 posed joints get bounded sphere lighting at pace \(pace)")
        }
        typealias P = AriWalkModel.Point
        check(AriWalkModel.cylinderAxis([P(x:0,y:0),P(x:0,y:0),P(x:0,y:0),P(x:0,y:0)]) == nil, "zero-length segment skips safely")
        check(AriWalkModel.cylinderAxis([P(x:0,y:0),P(x:1,y:0),P(x:1,y:0),P(x:0,y:0)]) == nil, "zero-width segment skips safely")
        check(AriWalkModel.cylinderAxis([P(x:.nan,y:0),P(x:1,y:0),P(x:1,y:1),P(x:0,y:1)]) == nil, "non-finite segment skips safely")
        let walker = AriWalker(); walker.walk(cycles: 3, now: 100)
        walker.advance(to: 100, model: m, reduceMotion: true)
        walker.advance(to: 101, model: m, reduceMotion: true)
        check(walker.amp == 0 && geometry(m.pose(phase: 0.7, amplitude: 0), m.rest), "Reduce Motion keeps Midnight at the exact rest pose")
        let out = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("output/ari-midnight")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for finish in [AriWalkModel.Finish.midnight, .grey, .graphite] {
            for scale in [1.0, 2.0] {
                let mark = AriMarkLayout(kind: .stackedQuiet, finish: finish, violet: finish != .graphite, small: true)
                let image = ImageRenderer(content: FrozenAri(mark: mark).frame(width: 240, height: 110))
                image.scale = scale
                guard let cg = image.cgImage else { throw NSError(domain: "AriMidnightTests", code: 1) }
                let bitmap = NSBitmapImageRep(cgImage: cg)
                guard let png = bitmap.representation(using: .png, properties: [:]) else { throw NSError(domain: "AriMidnightTests", code: 2) }
                try png.write(to: out.appendingPathComponent("\(finish.rawValue)-\(Int(scale))x.png"))
                check(cg.width == Int(240 * scale) && cg.height == Int(110 * scale), "native \(finish.rawValue) render at \(Int(scale))x has expected dimensions")
            }
        }
        print("AriMidnightTests: \(count) checks passed; frozen production Canvas previews in output/ari-midnight (not a running-app screenshot)")
    }
}

private struct FrozenAri: View {
    let mark: AriMarkLayout
    var body: some View {
        Canvas { context, size in
            AriRenderer.draw(mark, walker: AriWalker(), glint: false, into: &context, size: size)
        }
        .background(AriRenderer.color(mark.model.finish == .graphite ? "#f3f2f7" : "#0f0e12", 1))
    }
}
