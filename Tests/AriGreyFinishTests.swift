import Foundation
import SwiftUI
import AppKit

// Ari the Grey on Midnight. No provider, no app data; optionally writes a render for a person to look at.
@main struct AriGreyFinishTests {
    static func check(_ value: Bool, _ label: String) {
        guard value else { fatalError("FAIL: " + label) }
        print("PASS: " + label)
    }
    @MainActor static func main() throws {
        let grey = AriMarkLayout(kind: .stackedQuiet, finish: .grey, violet: true, small: true)
        let m = grey.model
        let colors = (m.legStops + m.ballStops + m.thoraxStops + (m.legDarkStops ?? [])).map { $0.hex.lowercased() }
        check(!colors.isEmpty && colors.allSatisfy { hex in
            let v = UInt32(hex.dropFirst(), radix: 16) ?? 0
            let r = Int(v >> 16 & 0xff), g = Int(v >> 8 & 0xff), b = Int(v & 0xff)
            return b - r <= 16 && abs(r - g) <= 4
        }, "grey has no violet in it, even when violet is requested")
        check(m.light && m.rimAlpha == 0.30, "grey is a light finish with the softer edge ring")
        check(m.thoraxStops.map(\.hex) != m.ballStops.map(\.hex) && m.legDarkStops != nil, "grey has its own front body and leg underside")
        check(grey.word?.hex == "#D6D5DE" && grey.word?.opacity == 1, "the wordmark is the flat light grey")
        let silver = AriMarkLayout(kind: .stackedQuiet, finish: .silver, violet: true, small: true)
        check(silver.model.legDarkStops == nil && silver.model.thoraxStops.map(\.hex) == silver.model.ballStops.map(\.hex) && silver.model.rimAlpha == 0.42 && silver.word?.opacity == 0.78, "silver is unchanged")
        let cream = AriMarkLayout(kind: .stackedQuiet, finish: .graphite, violet: false, small: true)
        check(cream.model.legDarkStops == nil && cream.model.rimAlpha == 0.55 && cream.word?.hex == "#22232b", "Parchment's Ari is unchanged")

        // Moving frames: legs mid-stride and body shifted, so her shading and contact shadow are checked in motion.
        let frames = [0.6, 0.9, 1.2, 1.5].map { seconds -> AriWalker in
            let w = AriWalker()
            w.mode = .loop
            for tick in 0...Int(seconds * 60) { w.advance(to: Double(tick) / 60, model: m, reduceMotion: false) }
            return w
        }
        let poses = frames.map { m.pose(phase: $0.phase, amplitude: $0.amp, pace: $0.pace) }
        let legs = poses.map { pose in pose.filter { $0.kind == .leg }.flatMap { $0.polygons.flatMap { $0.map { "\($0.x),\($0.y)" } } }.joined() }
        check(Set(legs).count == frames.count && frames.allSatisfy { $0.amp > 0 } && poses.allSatisfy { pose in pose.contains { $0.kind == .abd } && pose.contains { $0.kind == .pro } }, "her legs differ across walking frames, and the shadow's body parts are present in each")

        if let path = ProcessInfo.processInfo.environment["ARI_RENDER_PATH"] {
            let walker = AriWalker()
            let side = 250.0, size = CGSize(width: side, height: side * grey.viewBox.height / grey.viewBox.width)
            let view = VStack(spacing: 0) {
                ForEach([(grey, Color(red: 0.07, green: 0.07, blue: 0.09)), (silver, Color(red: 0.07, green: 0.07, blue: 0.09)), (cream, Color(red: 0.96, green: 0.93, blue: 0.87))].indices, id: \.self) { index in
                    let row = [(grey, Color(red: 0.07, green: 0.07, blue: 0.09)), (silver, Color(red: 0.07, green: 0.07, blue: 0.09)), (cream, Color(red: 0.96, green: 0.93, blue: 0.87))][index]
                    Canvas { context, canvas in
                        var c = context
                        AriRenderer.draw(row.0, walker: walker, glint: false, into: &c, size: canvas)
                    }.frame(width: size.width, height: size.height).padding(10).background(row.1)
                }
            }
            let sheet = VStack(spacing: 0) {
                ForEach(frames.indices, id: \.self) { index in
                    Canvas { context, canvas in
                        var c = context
                        AriRenderer.draw(grey, walker: frames[index], glint: true, into: &c, size: canvas)
                    }.frame(width: size.width, height: size.height).padding(10).background(Color(red: 0.07, green: 0.07, blue: 0.09))
                }
            }
            let moving = ImageRenderer(content: sheet)
            moving.scale = 4
            guard let movingImage = moving.cgImage,
                  let movingPNG = NSBitmapImageRep(cgImage: movingImage).representation(using: .png, properties: [:]) else { fatalError("FAIL: no moving render") }
            try movingPNG.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-walking.png")))
            let renderer = ImageRenderer(content: view)
            renderer.scale = 4
            guard let image = renderer.cgImage,
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { fatalError("FAIL: no render") }
            try png.write(to: URL(fileURLWithPath: path))
            print("Rendered " + path)
        }
    }
}
