import SwiftUI

/// "Close this column?" (Jason, Nov 11). Closing a column only hides that view:
/// the conversation and its draft stay saved in the sidebar. Kept as its own modifier
/// so the app's long view chain stays within the compiler's type-check budget.
struct CloseColumnConfirmation: ViewModifier {
    @Binding var id: UUID?
    let close: (UUID) -> Void
    private var shown: Binding<Bool> {
        Binding(get: { id != nil }, set: { if !$0 { id = nil } })
    }
    func body(content: Content) -> some View {
        content.alert("Close this column?", isPresented: shown, presenting: id) { target in
            Button("Close column") { close(target) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Your conversation and draft stay saved in the sidebar.")
        }
    }
}

/// The column close button (Jason, Nov 13): a small light-red circle with a white ×,
/// brighter red on hover and brighter still while pressed. The same in every theme; the
/// white × keeps contrast in dark and light. The colour change is instant with Reduce
/// Motion. The hit area stays 30 × 30 points, as before.
struct CloseColumnButtonStyle: ButtonStyle {
    static let rest = Color(red: 0.87, green: 0.36, blue: 0.36)
    static let hover = Color(red: 0.94, green: 0.26, blue: 0.26)
    static let pressed = Color(red: 1.0, green: 0.18, blue: 0.18)
    static let diameter: CGFloat = 18
    func makeBody(configuration: Configuration) -> some View { Circled(configuration: configuration) }
    private struct Circled: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            let fill = configuration.isPressed ? CloseColumnButtonStyle.pressed : hovering && enabled ? CloseColumnButtonStyle.hover : CloseColumnButtonStyle.rest
            ZStack {
                Circle().fill(fill)
                configuration.label.font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
            }
            .frame(width: CloseColumnButtonStyle.diameter, height: CloseColumnButtonStyle.diameter)
            .opacity(enabled ? 1 : 0.45)
            .frame(width: 30, height: 30)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: fill)
        }
    }
}
