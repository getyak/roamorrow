import SwiftUI

/// RAM takes a step when route progress changes. WidgetKit drives the transition from the
/// last rendered pose, including while the host app is suspended.
struct RouteWalkingMascot: View {
    let stop: Int
    var size: CGFloat = 30
    var showsTile = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    private var stride: Double { stop.isMultiple(of: 2) ? 1 : -1 }

    var body: some View {
        ZStack {
            if showsTile {
                RoundedRectangle(cornerRadius: size * 0.29)
                    .fill(IP.routeTile)
            }

            Capsule()
                .fill(IP.routeMint.opacity(0.62))
                .frame(width: size * 0.27, height: size * 0.115)
                .rotationEffect(.degrees(-17 * stride))
                .offset(x: -size * 0.14, y: size * (0.30 + 0.035 * stride))

            Capsule()
                .fill(IP.routeMint)
                .frame(width: size * 0.27, height: size * 0.115)
                .rotationEffect(.degrees(17 * stride))
                .offset(x: size * 0.15, y: size * (0.30 - 0.035 * stride))

            Image(decorative: "RouteMascot")
                .resizable()
                .scaledToFit()
                .frame(width: size * 0.78, height: size * 0.74)
                .rotationEffect(.degrees(6 * stride))
                .offset(x: size * 0.055 * stride, y: -size * 0.055)
        }
        .frame(width: size, height: size)
        .animation(dimmed || reduceMotion ? nil : .spring(duration: 0.42, bounce: 0.22), value: stop)
    }
}
