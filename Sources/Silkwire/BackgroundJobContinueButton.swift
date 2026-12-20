import SwiftUI

/// The same task-addressed action is available on the stop line and the chooser.
struct BackgroundJobContinueButton: View {
    let job: BackgroundJobChain.Choice
    var namesTask = false
    let action: (UUID) -> Void

    var body: some View {
        Button(namesTask ? "Continue " + job.title : "Continue") { action(job.id) }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Continue " + job.title)
            .accessibilityIdentifier("continue-background-job-" + job.id.uuidString.lowercased())
    }
}

/// On an ended job's card and on its result line. The only thing that runs the same job again.
struct BackgroundJobRetryButton: View {
    let title: String
    let action: () -> Void
    @State private var pressed = false

    var body: some View {
        // A second click before the card shows the new job does nothing (the desk refuses it too).
        Button("Retry") { pressed = true; action(); Task { try? await Task.sleep(for: .seconds(2)); pressed = false } }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(pressed)
            .help("Runs this exact job once more, at the same revision.")
            .accessibilityLabel("Retry " + title)
    }
}
