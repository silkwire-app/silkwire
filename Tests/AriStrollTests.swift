import AppKit
import SwiftUI

// Ari rests, walks a varied distance, never leaves the wire and never slides her feet.
// Also renders the size choices for Jason into output/ari-sizes.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

@main struct AriStrollTests {
    static var failures = 0
    static func check(_ pass: Bool, _ label: String) {
        if !pass { failures += 1 }
        print((pass ? "PASS " : "FAIL ") + label)
    }
    @MainActor static func render() throws {
        let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("output/ari-sizes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, finish, scheme, background) in [("midnight", AriWalkModel.Finish.grey, ColorScheme.dark, Color(red: 0.09, green: 0.09, blue: 0.11)),
                                                   ("parchment", AriWalkModel.Finish.graphite, ColorScheme.light, Color(red: 0.96, green: 0.94, blue: 0.90))] {
            for width: CGFloat in [44, 56, 72] {
                let view = AriOnWire(reduceMotion: true, ariWidth: width, finish: finish)
                    .frame(width: 242).padding(14).background(background).environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 3
                guard let image = renderer.nsImage, let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]) else {
                    check(false, "\(name) \(Int(width)) renders"); continue
                }
                try png.write(to: folder.appendingPathComponent("ari-\(name)-\(Int(width)).png"))
                check(png.count > 1000, "\(name) \(Int(width)) renders")
            }
        }
    }
    @MainActor static func main() throws {
        var generator = SeededGenerator(state: 7)
        var starts: [Double] = []
        for _ in 0..<200 { starts.append(AriStroll(using: &generator).position) }
        check(starts.allSatisfy { (0.08...0.92).contains($0) }, "every start is on the wire, away from the very ends")
        check(Set(starts.map { Int($0 * 5) }).count >= 4, "starts are spread along the wire")
        let rests = (0..<200).map { _ in AriStroll.rest(using: &generator) }, strides = (0..<200).map { _ in AriStroll.strides(using: &generator) }
        check(rests.allSatisfy { $0 >= 45 && $0 <= 180 } && rests.max()! - rests.min()! > 60, "rests vary and she stays still most of the time")
        check(strides.allSatisfy { $0 >= 3 && $0 <= 14 } && strides.max()! - strides.min()! > 5, "walks are sometimes short and sometimes long")

        for _ in 0..<40 {
            let stroll = AriStroll(using: &generator)
            stroll.turn(using: &generator)
            if stroll.position < AriStroll.endZone { check(stroll.heading == 1, "near the left end she heads right") }
            if stroll.position > 1 - AriStroll.endZone { check(stroll.heading == -1, "near the right end she heads left") }
        }
        let stroll = AriStroll(using: &generator)
        stroll.turn(using: &generator)
        let artwork = AriWalkModel(L: 100, finish: .grey), parts = artwork.pose(phase: 0, amplitude: 0, pace: 0)
        let body = parts.first { $0.kind == .abd }!.center.x, head = parts.first { $0.kind == .pro }!.center.x
        check(head < body, "her artwork faces left")
        var walks = 0, moonwalks = 0
        for _ in 0..<4000 {
            stroll.turn(using: &generator); walks += 1
            if stroll.moonwalking { moonwalks += 1 }
            if stroll.mirrored != ((stroll.heading > 0) != stroll.moonwalking) { check(false, "she faces the wrong way") }
        }
        check(moonwalks > walks / 12 && moonwalks < walks / 5, "she moonwalks only occasionally")
        let start = stroll.position
        stroll.follow(distance: 100, scale: 0.5, travel: 200)
        check(stroll.position == start, "the first reading after a turn does not move her")
        stroll.follow(distance: 100, scale: 0.5, travel: 200)
        check(stroll.position == start, "no steps, no movement")
        stroll.follow(distance: 104, scale: 0.5, travel: 200)
        check(abs(abs(stroll.position - start) - 0.01) < 1e-9, "she moves exactly as far as her feet walked")
        var reached = false, distance = 104.0
        for _ in 0..<500 where !reached { distance += 4; reached = stroll.follow(distance: distance, scale: 0.5, travel: 200) }
        check(reached && (stroll.position == 0 || stroll.position == 1), "she stops at the end of the wire")
        try render()
        print(failures == 0 ? "AriStrollTests: all passed" : "AriStrollTests: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
