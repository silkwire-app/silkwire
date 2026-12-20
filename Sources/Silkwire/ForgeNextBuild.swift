import SwiftUI

/// "#41" for card F000041; other IDs as they are.
enum ForgeCardNumber {
    static func display(_ id: String) -> String {
        guard id.hasPrefix("F"), let number = Int(id.dropFirst()) else { return id }
        return "#\(number)"
    }
}

/// Next Build, at the top of Forge (Forge phase 1, design A1 and A3). Closed, it shows the
/// release, the summary line and the release after. Open, it lists the features planned for the
/// release, each opening its card, then the release-only steps. "Included" comes only from the
/// latest combined-build record; there is nothing here to tick.
struct ForgeNextBuildSection: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject var presenter: WorkbenchPresenter
    let summary: NextBuildSummary
    @State private var moveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if presenter.nextBuildOpen {
                Rectangle().fill(WB.line).frame(height: 1).padding(.vertical, 12)
                features
                Rectangle().fill(WB.line).frame(height: 1).padding(.vertical, 12)
                steps
            }
        }
        .padding(14)
        .background(WB.field.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WB.line2).allowsHitTesting(false))
        .accessibilityElement(children: .contain).accessibilityLabel("Next Build")
        .agentTestMark("nextBuild:" + (presenter.nextBuildOpen ? "open" : "closed"))
    }

    private var header: some View {
        Button { presenter.nextBuildOpen.toggle() } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(WB.ink2)
                        .rotationEffect(.degrees(presenter.nextBuildOpen ? 90 : 0))
                    Text("Next Build").font(.wb(15, .semibold)).foregroundStyle(WB.ink)
                    ForgeReleasePill(release: summary.release)
                    Spacer(minLength: 0)
                }
                Text(summary.summaryLine).font(.wb(13)).foregroundStyle(WB.ink).fixedSize(horizontal: false, vertical: true)
                if let then = summary.thenLine {
                    Text(then).font(.wb(12)).foregroundStyle(WB.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Next Build, " + summary.release + ". " + summary.summaryLine + (summary.thenLine.map { ". " + $0 } ?? ""))
        .accessibilityHint(presenter.nextBuildOpen ? "Closes Next Build" : "Opens Next Build")
        .accessibilityAddTraits(.isHeader)
    }

    private var features: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Features for " + summary.release).font(.wb(13.5, .semibold)).foregroundStyle(WB.ink)
                Text("each one opens its card").font(.wb(12)).foregroundStyle(WB.ink2)
                Spacer(minLength: 0)
                Text("\(summary.features.count)").font(.wb(12)).foregroundStyle(WB.ink2)
            }
            ForEach(summary.features) { feature in row(feature) }
            if let moveError {
                Text(moveError).font(.wb(12.5)).foregroundStyle(WB.warn).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Text("Proposed: we’d like it in. Ready to include: it passed review. Included: read from the combined build itself, never ticked by hand."
                 + (summary.later.map { " Moving a feature to " + $0 + " changes the release on its card. Nothing is copied." } ?? ""))
                .font(.wb(11.5)).foregroundStyle(WB.ink3).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ feature: NextBuildSummary.Feature) -> some View {
        HStack(alignment: .center, spacing: 10) {
            rowButton(feature)
            moveButton(feature)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(WB.surf, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WB.line).allowsHitTesting(false))
    }

    private func rowText(_ feature: NextBuildSummary.Feature) -> some View {
        let number: String = ForgeCardNumber.display(feature.item.id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ForgeLabelPill(label: feature.label)
                Text(number).font(.wb(12)).foregroundStyle(WB.ink3)
                Text(feature.item.title).font(.wb(13.5, .semibold)).foregroundStyle(WB.ink)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            Text(feature.detail).font(.wb(12)).foregroundStyle(WB.ink2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func rowButton(_ feature: NextBuildSummary.Feature) -> some View {
        let spoken: String = feature.label.rawValue + ", " + ForgeCardNumber.display(feature.item.id) + " " + feature.item.title + ". " + feature.detail
        let mark: String = "nextBuild.row." + feature.item.id + ":" + feature.label.rawValue
        return Button { presenter.openCard = feature.item.id } label: {
            rowText(feature).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(spoken)
        .accessibilityHint("Opens the card")
        .agentTestMark(mark)
    }

    @ViewBuilder private func moveButton(_ feature: NextBuildSummary.Feature) -> some View {
        if let later = summary.later, feature.label != .included {
            Button("Move to " + later) { moveError = presenter.setRelease(feature.item, to: later, store: store) }
                .buttonStyle(WorkbenchButtonStyle(kind: .plain, small: true))
                .help("Changes this card’s release to " + later + ". Nothing is copied.")
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Release steps").font(.wb(13.5, .semibold)).foregroundStyle(WB.ink)
                Text("these belong to no card").font(.wb(12)).foregroundStyle(WB.ink2)
            }
            ForEach(Array(summary.steps.enumerated()), id: \.element.id) { index, step in stepRow(index, step) }
        }
    }

    private func stepMarker(_ index: Int, _ step: NextBuildSummary.Step) -> some View {
        ZStack {
            Circle().strokeBorder(step.done ? WB.acc : WB.line2, lineWidth: 1.5).frame(width: 20, height: 20)
            if step.done { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(WB.acc) }
            else { Text("\(index + 1)").font(.wb(10.5, .semibold)).foregroundStyle(WB.ink2) }
        }
    }

    private func stepRow(_ index: Int, _ step: NextBuildSummary.Step) -> some View {
        let spoken: String = step.name + ", " + step.owner + ": " + step.status
        let mark: String = "nextBuild.step." + step.name + ":" + step.status
        return HStack(alignment: .top, spacing: 10) {
            stepMarker(index, step)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.name).font(.wb(13, .semibold)).foregroundStyle(WB.ink)
                Text(step.status).font(.wb(12)).foregroundStyle(WB.ink2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Text(step.owner).font(.wb(11)).foregroundStyle(WB.ink2)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .overlay(Capsule().strokeBorder(WB.line2))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spoken)
        .agentTestMark(mark)
    }
}

/// The release on a card ("Beta 15").
struct ForgeReleasePill: View {
    let release: String
    var body: some View {
        Text(release).font(.wb(11.5)).foregroundStyle(WB.ink)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .overlay(Capsule().strokeBorder(WB.line2))
            .accessibilityLabel("Release " + release)
    }
}

/// Proposed / Ready to include / Included.
struct ForgeLabelPill: View {
    let label: NextBuildLabel
    var body: some View {
        let color: Color = label == .included ? WB.ok : label == .readyToInclude ? WB.acc : WB.ink2
        Text(label.rawValue).font(.wb(11)).foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .overlay(Capsule().strokeBorder(color.opacity(0.7)))
            .fixedSize()
    }
}
