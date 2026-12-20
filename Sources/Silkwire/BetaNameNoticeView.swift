import SwiftUI

/// The Beta name notice (BetaNameDisclosure): shown over the main window, and in Settings,
/// while a library that keeps the user's name hidden hasn't answered it. Nothing behind it
/// connects until "Continue despite name exposure" is saved; "Quit" closes Silkwire.
struct BetaNameNoticeView: View {
    @ObservedObject var store: ConversationStore
    @State private var details = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "person.crop.circle.badge.exclamationmark").font(.system(size: 22)).foregroundStyle(SetupColors.warn).accessibilityHidden(true)
                Text(BetaNameDisclosure.noticeTitle).font(.system(size: 19, weight: .semibold)).foregroundStyle(SetupColors.text)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            }
            Text(BetaNameDisclosure.noticeBody).font(.system(size: 14)).foregroundStyle(SetupColors.text2).fixedSize(horizontal: false, vertical: true)
            SetupFoldOut(expanded: $details) {
                ForEach(BetaNameDisclosure.noticeDetails, id: \.self) { Text($0) }
            }
            if let problem = store.nameNoticeProblem {
                Text(problem).font(.system(size: 12.5)).foregroundStyle(SetupColors.warn).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Spacer(minLength: 0)
                Button(BetaNameDisclosure.quitTitle) { store.quitForNameNotice() }
                    .buttonStyle(SetupSecondaryButtonStyle()).keyboardShortcut(.cancelAction)
                Button(BetaNameDisclosure.continueTitle) { store.acknowledgeNameNotice() }
                    .buttonStyle(SetupPrimaryButtonStyle())
            }.padding(.top, 4)
        }
        .padding(28)
        .frame(width: 520, alignment: .leading)
        .background(SetupColors.window, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(SetupColors.line))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
        .accessibilityElement(children: .contain)
    }
}

/// Covers the whole window, dimmed, while the notice waits: nothing behind it can be used.
struct BetaNameNoticeCover: View {
    @ObservedObject var store: ConversationStore
    var body: some View {
        if store.nameNoticeHeld {
            ZStack {
                Color.black.opacity(0.35).ignoresSafeArea().contentShape(Rectangle()).onTapGesture {}
                BetaNameNoticeView(store: store)
            }
        }
    }
}
