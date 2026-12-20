import Foundation
import SwiftUI

@main struct SidePanelsTests {
    @MainActor static func main() {
        let defaults = IsolatedDefaults(suiteName: "SidePanels-" + UUID().uuidString)!
        let state = AlexandriaState(defaults: defaults)
        let panels: [AlexandriaState.Drawer] = [.alexandria, .future, .workbench]
        for first in panels {
            for second in panels {
                state.setDrawer(first, open: true)
                state.toggleDrawer(second)
                precondition(state.drawer == (first == second ? nil : second), "Rail buttons toggle or replace the selected drawer")
                precondition([state.open, state.futureOpen, state.featuresOpen].filter { $0 }.count <= 1)
            }
        }
        state.open = true
        state.startNew(in: .shared, projectID: UUID())
        let drafts = state.drafts
        precondition(state.reading && !drafts.isEmpty)
        state.toggleDrawer(.workbench)
        precondition(state.featuresOpen && !state.reading && state.drafts == drafts)
        let future = UUID()
        state.showFutureItem(future)
        precondition(state.futureOpen && state.futureItem == future)
        state.show(page: UUID())
        precondition(state.open && state.reading && state.futureItem == nil && state.drafts == drafts)
        state.setDrawer(.workbench, open: false)
        precondition(state.open, "A stale close must not close the newly selected drawer")
        print("SidePanelsTests: all passed")
    }
}
