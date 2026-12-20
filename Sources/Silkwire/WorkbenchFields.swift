import SwiftUI
import AppKit

private struct WorkbenchField: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let roles = AppearanceFollow.shared.darkPalette.dark
        let fill = dark ? roles.raised.color : Color(red: 0.973, green: 0.957, blue: 0.929)
        let edge = dark ? roles.fieldEdge.color : Color(red: 0.725, green: 0.662, blue: 0.584)
        return content
            .background(fill, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(edge).allowsHitTesting(false))
    }
}

extension View {
    func workbenchField() -> some View { modifier(WorkbenchField()) }
}

struct WorkbenchSingleLine: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    /// Lets the Edit sheet move focus here when Save refuses this field.
    var focus: FocusState<WorkbenchRecordsField?>.Binding? = nil
    var field: WorkbenchRecordsField? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.callout.weight(.semibold))
            Group {
                if let focus, let field { TextField(placeholder, text: $text).focused(focus, equals: field) }
                else { TextField(placeholder, text: $text) }
            }.textFieldStyle(.plain)
                .multilineTextAlignment(.leading).font(.system(size: 13)).accessibilityLabel(label)
                .padding(.horizontal, 9).frame(height: 34)
                .workbenchField()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WorkbenchMultiline: View {
    let label: String
    var note: String? = nil
    let placeholder: String
    @Binding var text: String
    let height: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(label).font(.callout.weight(.semibold))
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
            WorkbenchTextEditor(label: label, text: $text)
                .frame(height: height)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty, !placeholder.isEmpty {
                        Text(placeholder).font(.system(size: 13)).foregroundStyle(.secondary)
                            .padding(.leading, 9).padding(.top, 6)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .workbenchField()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WorkbenchMenu<Options: View>: View {
    let title: String
    let value: String
    let options: () -> Options

    init(_ title: String, value: String, @ViewBuilder options: @escaping () -> Options) {
        self.title = title
        self.value = value
        self.options = options
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.semibold))
            Menu(content: options) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(SilkwireTheme.accent)
                    Text(value).font(.system(size: 13)).foregroundStyle(.primary).lineLimit(1)
                    Spacer(minLength: 0)
                }.padding(.horizontal, 10).frame(height: 34).contentShape(Rectangle())
            }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(maxWidth: .infinity, alignment: .leading)
                .workbenchField().accessibilityLabel(title).accessibilityValue(value)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Keep Return with the text system, independently of the sheet's buttons.
class WorkbenchTextView: NSTextView {
    override func doCommand(by selector: Selector) {
        if selector == #selector(insertNewline(_:)) || selector == #selector(insertLineBreak(_:)) {
            insertText("\n", replacementRange: selectedRange())
        } else { super.doCommand(by: selector) }
    }
}

private struct WorkbenchTextEditor: NSViewRepresentable {
    let label: String
    @Binding var text: String

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = WorkbenchTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        view.identifier = NSUserInterfaceItemIdentifier(label)
        view.setAccessibilityLabel(label)
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = .systemFont(ofSize: 13)
        view.textColor = .labelColor
        view.insertionPointColor = .labelColor
        view.alignment = .left
        view.textContainerInset = NSSize(width: 9, height: 6)
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.string = text
        view.delegate = context.coordinator
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let view = scroll.documentView as? WorkbenchTextView, view.string != text else { return }
        view.string = text
    }
}
