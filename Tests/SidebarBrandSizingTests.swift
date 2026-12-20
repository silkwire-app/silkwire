import Foundation

// Geometry regression: Ari alone on the sidebar divider (fix 1), and the stacked mark itself.
@main struct SidebarBrandSizingTests {
    static func main() throws {
        let app = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
        // Sidebar fix 1 (Jason's mockup, Dec 3): Ari alone at the top, sitting on the divider line, centred
        // at every sidebar width. No word mark, no web line.
        guard let start = app.range(of: "private var sidebar: some View {"), let end = app.range(of: "private func rooms(_ project: Project)", range: start.upperBound..<app.endIndex) else {
            fatalError("Sidebar body unavailable")
        }
        let sidebar = String(app[start.lowerBound..<end.lowerBound])
        precondition(sidebar.contains("AriOnDivider(lineY: sidebarDividerY, reduceMotion: store.preferences.reduceMotion)"), "Ari is at the top of the sidebar")
        precondition(!sidebar.contains("AriWalkingMark(") && !sidebar.contains("AriSidebarMark()") && !sidebar.contains("AriOnWire("), "No word mark and no web line in the sidebar")
        precondition(app.contains("sidebar.navigationSplitViewColumnWidth(min: SidebarLayout.minimumWidth, ideal: SidebarLayout.openingWidth, max: SidebarLayout.maximumWidth)")
                     && SidebarLayout.minimumWidth == 236 && SidebarLayout.openingWidth == 290 && SidebarLayout.maximumWidth == 420, "The sidebar opens at 290 pt, in a 236-420 pt range")
        for finish in [AriWalkModel.Finish.graphite, .midnight] {
            let mark = AriMarkLayout(kind: .strand, finish: finish, violet: finish == .midnight, small: true)
            precondition(mark.word == nil, "Ari's mark here carries no word")
            for sidebarWidth in [236.0, 278.0, 350.0] {
                let lineY = SiloLayout.headerRowHeight + 2 * SiloLayout.headerVerticalPadding
                let place = AriSidebar.dividerPlacement(width: sidebarWidth, lineY: lineY, mark: mark)
                precondition(abs(place.midX - sidebarWidth / 2) < 0.01, "Ari is centred")
                let feet = place.minY - mark.viewBox.minY * place.height / mark.viewBox.height
                precondition(abs(feet - (lineY - AriSidebar.dividerThickness / 2)) < 0.01, "Her feet rest on the line")
                precondition(place.minY >= -0.5 && place.width < sidebarWidth, "She fits above the line and inside the sidebar")
                print("PASS: \(finish) \(sidebarWidth) pt: Ari centred at \(place.midX), feet on the line at \(feet) pt, \(place.width) pt wide")
            }
        }
        for finish in [AriWalkModel.Finish.graphite, .silver] {
            let mark = AriMarkLayout(kind: .stackedQuiet, finish: finish, violet: finish == .silver, small: true)
            let strandFraction = (mark.strandX1 - mark.strandX0) / mark.viewBox.width
            precondition(strandFraction > 0.95 && strandFraction <= 1)
            precondition(mark.word != nil)
            for sidebarWidth in [245.0, 278.0, 350.0] {
                let available = sidebarWidth - 28
                let scale = available / mark.viewBox.width
                let priorScale = 200 / mark.viewBox.width
                precondition(scale > priorScale, "Ari and her outlined wordmark grow together at every supported width")
                let wire = (mark.strandX1 - mark.strandX0) * scale
                precondition(wire / available > 0.95 && wire <= available)
                precondition(mark.viewBox.height * scale > 0)
                print("PASS: sidebar \(sidebarWidth) pt, mark \(available) pt, strand \(wire) pt, scale versus old cap \(scale / priorScale)")
            }
        }
        print("PASS: Ari alone on the sidebar divider, centred at 236-350 pt; the stacked mark keeps its near-full-width strand and proportional scaling")
    }
}
