import SwiftUI
import AppKit

enum WorkbenchLayout {
    static let railWidth: CGFloat = 66
    /// Workbench opens over the rooms as its own panel (Jason, Nov 22): the rooms never move or
    /// narrow. Its default width reads a full prompt comfortably (about 75 characters a line).
    static let defaultPanelWidth: CGFloat = 600
    static let minimumPanelWidth: CGFloat = 380
    static let maximumPanelWidth: CGFloat = 1100
    /// How much of the room always shows to the left of the panel, so it reads as over the chat.
    static let roomPeek: CGFloat = 48
    /// Jason's dragged width, remembered between launches.
    static let widthKey = "workbench.panelWidth.v1"
    static let sheetWidth: CGFloat = 860
    static let sidebarWidth: CGFloat = 236
    /// The panel's width in a detail area this wide: Jason's width, kept inside the window
    /// (the drawer rule all three panels share, `PanelDrawer`).
    static func panelWidth(detailWidth: CGFloat, preferred: CGFloat) -> CGFloat {
        PanelDrawer.workbenchWidth(detailWidth: detailWidth, preferred: preferred)
    }
}

/// Workbench as a panel over the rooms, to the left of the rail. Its left edge drags to resize;
/// the width is remembered. Opening and closing it never changes the rooms underneath: their width,
/// scroll position and drafts stay exactly as they were.
struct WorkbenchPanel: View {
    @ObservedObject var store: ConversationStore
    let detailWidth: CGFloat
    var close: () -> Void
    var showFutureItem: (UUID) -> Void = { _ in }
    @AppStorage(WorkbenchLayout.widthKey, store: SilkwireDefaults.store) private var preferred = Double(WorkbenchLayout.defaultPanelWidth)

    var body: some View {
        let width = WorkbenchLayout.panelWidth(detailWidth: detailWidth, preferred: CGFloat(preferred))
        FeaturesDrawer(store: store, close: close, showFutureItem: showFutureItem)
            .frame(width: width)
            // Future's finish (Panels 1): its own rounded sheet beside the rail, over the rooms.
            .panelDrawerChrome(WB.surf)
            .panelResize("workbench", label: "Resize Forge", width: width, preferred: $preferred,
                         limits: WorkbenchLayout.minimumPanelWidth...WorkbenchLayout.maximumPanelWidth)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                if AgentTestWorkbench.recording { AgentTestWorkbench.panelWidth = frame.width; AgentTestWorkbench.drawerFrames["workbench"] = frame }
            }
    }
}

/// The window-wide layer for the Edit work sheet and the large screenshot view.
struct WorkbenchOverlay: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject var presenter: WorkbenchPresenter

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                if let snapshot = presenter.editing {
                    WB.scrim.ignoresSafeArea().contentShape(Rectangle()).onTapGesture {}
                        .accessibilityHidden(true)
                    FeatureEditor(store: store, snapshot: snapshot, saved: { presenter.refresh(store) }, close: { presenter.editing = nil })
                        .id(snapshot.id + ":\(snapshot.revision)")
                        .frame(width: min(WorkbenchLayout.sheetWidth, geometry.size.width - 40))
                        .frame(maxHeight: max(300, geometry.size.height - 28))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.06)))
                        .shadow(color: .black.opacity(0.55), radius: 40, y: 20)
                        .padding(.top, 14)
                        .accessibilityAddTraits(.isModal)
                        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                }
                if let lightbox = presenter.lightbox {
                    WorkbenchLightboxView(store: store, presenter: presenter, lightbox: lightbox)
                        .transition(.opacity)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
        }
        .animation(.easeOut(duration: 0.15), value: presenter.editing?.id)
    }
}

/// The large screenshot view: the image over a dark scrim, its badge and caption,
/// "1 of 2", ‹ › to move and Esc to close.
struct WorkbenchLightboxView: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject var presenter: WorkbenchPresenter
    let lightbox: WorkbenchLightbox
    @State private var image: NSImage?
    @State private var failure: String?

    private var index: Int { lightbox.group.firstIndex { $0.id == lightbox.current } ?? 0 }
    private var shot: FeatureScreenshot? { lightbox.group.indices.contains(index) ? lightbox.group[index] : nil }

    var body: some View {
        ZStack {
            Color(red: 5 / 255, green: 4 / 255, blue: 9 / 255).opacity(0.82).ignoresSafeArea()
                .contentShape(Rectangle()).onTapGesture { presenter.lightbox = nil }
            VStack(spacing: 12) {
                Group {
                    if let image { Image(nsImage: image).resizable().scaledToFit() }
                    else if let failure { Text(failure).foregroundStyle(Color(white: 0.92)) }
                    else { ProgressView() }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .shadow(color: .black.opacity(0.6), radius: 30, y: 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 70).padding(.top, 80)
                if let shot {
                    HStack(spacing: 10) {
                        let result = shot.isResult
                        Text(result ? lightbox.builder + "’s result" : "Your reference")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(result ? Color.white : Color(red: 20 / 255, green: 18 / 255, blue: 28 / 255))
                            .padding(.horizontal, 8).frame(height: 20)
                            .background(result ? Color(red: 111 / 255, green: 79 / 255, blue: 230 / 255) : Color(red: 236 / 255, green: 235 / 255, blue: 241 / 255), in: RoundedRectangle(cornerRadius: 6))
                        Text(shot.caption).foregroundStyle(Color(red: 236 / 255, green: 235 / 255, blue: 241 / 255))
                        Text("\(index + 1) of \(lightbox.group.count)").foregroundStyle(Color(red: 169 / 255, green: 168 / 255, blue: 182 / 255))
                    }.font(.system(size: 14))
                }
                HStack(spacing: 8) {
                    if lightbox.group.count > 1 {
                        Button { step(-1) } label: { Image(systemName: "chevron.left") }.accessibilityLabel("Previous screenshot")
                            .keyboardShortcut(.leftArrow, modifiers: [])
                        Button { step(1) } label: { Image(systemName: "chevron.right") }.accessibilityLabel("Next screenshot")
                            .keyboardShortcut(.rightArrow, modifiers: [])
                    }
                    Button { presenter.lightbox = nil } label: {
                        Text("Close"); Text("esc").font(.system(size: 12)).foregroundStyle(Color(white: 0.66))
                            .padding(.horizontal, 5).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(white: 0.3)))
                    }.keyboardShortcut(.cancelAction)
                }
                .buttonStyle(LightboxButtonStyle())
            }.padding(20)
        }
        .environment(\.colorScheme, .dark)
        .task(id: lightbox.current) { load() }
        .accessibilityAddTraits(.isModal)
    }

    private func step(_ by: Int) {
        guard !lightbox.group.isEmpty else { return }
        var next = lightbox
        next.current = lightbox.group[(index + by + lightbox.group.count) % lightbox.group.count].id
        presenter.lightbox = next
    }

    private func load() {
        image = nil; failure = nil
        guard let shot, let service = store.featuresService(project: lightbox.projectID, room: lightbox.roomID) else {
            failure = "Forge unavailable."; return
        }
        do { image = NSImage(data: try service.file.screenshot(shot).data) }
        catch { failure = error.localizedDescription }
    }
}

private struct LightboxButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.label }
            .font(.system(size: 13.5)).foregroundStyle(Color(red: 236 / 255, green: 235 / 255, blue: 241 / 255))
            .padding(.horizontal, 12).frame(height: 31)
            .background(Color(red: 33 / 255, green: 30 / 255, blue: 44 / 255), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(red: 59 / 255, green: 55 / 255, blue: 73 / 255)))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}
