import SwiftUI

enum CompanionPanelLevel: Equatable { case collapsed, expanded }

/// A persistent panel, separate from the modal presenter and the durable task state.
struct CompanionMapPanel<Summary: View, Header: View, Content: View>: View {
    @Binding var level: CompanionPanelLevel
    var expandedHeight: CGFloat
    var availableHeight: CGFloat
    var desktop = false
    @ViewBuilder var summary: () -> Summary
    @ViewBuilder var header: () -> Header
    @ViewBuilder var content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @GestureState private var drag: CGFloat = 0
    @ScaledMetric(relativeTo: .headline) private var titleHeight: CGFloat = 23
    private var restingHeight: CGFloat {
        if level == .collapsed { return max(44, titleHeight) + (desktop ? 20 : 32) }
        return min(max(expandedHeight, typeSize.isAccessibilitySize ? availableHeight * 0.75 : 0), availableHeight)
    }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: desktop ? 21 : 29, style: .continuous)
        VStack(spacing: 0) {
            if !desktop {
                Capsule().fill(CompanionHomeStyle.secondaryInk.opacity(0.33))
                    .frame(width: 32, height: 4)
                    .frame(maxWidth: .infinity).frame(height: 22)
                    .contentShape(Rectangle())
                .accessibilityHidden(true)
                .gesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
                    .updating($drag) { value, state, _ in state = value.translation.height }
                    .onEnded { value in
                        let travel = value.predictedEndTranslation.height
                        changeLevel(travel > 30 ? .collapsed : travel < -30 ? .expanded : level)
                    })
            }
            if level == .collapsed {
                summary().padding(.leading, 16).padding(.trailing, 10).padding(.bottom, 10)
            } else {
                header().padding(.horizontal, 18)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        content()
                    }.padding(.horizontal, 18).padding(.bottom, 16)
                }
                .scrollDismissesKeyboard(.interactively)
                .accessibilityIdentifier("companion.panel.content")
            }
        }
        .padding(.top, desktop ? 10 : 0)
        .frame(maxWidth: .infinity)
        .frame(height: min(max(restingHeight - drag, desktop ? 64 : 72), availableHeight), alignment: .top)
        .background(.regularMaterial, in: shape)
        .background(reduceTransparency ? CompanionHomeStyle.paper : .clear, in: shape)
        .overlay(shape.strokeBorder(CompanionHomeStyle.line, lineWidth: 0.5))
        .clipShape(shape)
        .shadow(color: .black.opacity(0.06), radius: 14, y: 5)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.map.panel")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: changeLevel(.expanded)
            case .decrement: changeLevel(.collapsed)
            @unknown default: break
            }
        }
    }
    private func changeLevel(_ value: CompanionPanelLevel) {
        withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.94)) { level = value }
    }
}
