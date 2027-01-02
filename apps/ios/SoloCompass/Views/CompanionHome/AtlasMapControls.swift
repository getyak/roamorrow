import CoreLocation
import MapKit
import SwiftUI

/// Three explicit spatial anchors for the atlas: city context, the selected
/// period's footprint, and a street-corner view of one place.
struct AtlasScaleControl: View {
    let selected: AtlasMapScale?
    let onSelect: (AtlasMapScale) -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var shape: Capsule { Capsule() }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(AtlasMapScale.allCases) { scale in
                let isSelected = selected == scale
                Button { onSelect(scale) } label: {
                    Text(FootprintText.text(scale.titleKey))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 9)
                        .frame(minWidth: 44, minHeight: 36)
                        .foregroundStyle(isSelected ? CompanionHomeStyle.paper : CompanionHomeStyle.ink)
                        .background(isSelected ? CompanionHomeStyle.accent : .clear, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(FootprintText.text(scale.titleKey)))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("atlas.scale.\(scale.rawValue)")
            }
        }
        .padding(3)
        .background(reduceTransparency ? CompanionHomeStyle.paper : CompanionHomeStyle.paper.opacity(0.94), in: shape)
        .overlay(shape.strokeBorder(CompanionHomeStyle.line, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.1), radius: 9, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("atlas.scale")
    }
}

/// Persistent overview of the selected period. It shows the full footprint,
/// the current viewport rectangle and the current location, so zooming into a
/// street corner never removes the sense of where you are on the whole map.
struct AtlasMiniMap: View {
    let page: AtlasDay
    let view: FootprintPostcardViewport
    let mapSize: CGSize
    let location: CLLocationCoordinate2D?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let size = CGSize(width: 104, height: 84)
    private let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
    private let locationTint = Color(red: 0.16, green: 0.43, blue: 0.86)

    var body: some View {
        if let bounds = page.bounds {
            let geometry = AtlasMiniMapGeometry(bounds: bounds, size: size)
            Canvas { context, _ in
                draw(page.overview, in: &context, geometry: geometry)
                if let location { drawLocation(location, in: &context, geometry: geometry) }
                let card = CGRect(origin: .zero, size: size).insetBy(dx: 3, dy: 3)
                let rect = geometry.viewportRect(for: view, mapSize: mapSize).intersection(card)
                // Only draw the viewport window when the viewer is actually
                // inside a part of the overview; a full-frame rectangle would
                // read like a grey tint and stray border lines.
                if !rect.isNull, rect.width > 4, rect.height > 4,
                   rect.width * rect.height < card.width * card.height * 0.78 {
                    let path = Path(roundedRect: rect, cornerRadius: 4)
                    context.fill(path, with: .color(CompanionHomeStyle.ink.opacity(0.06)))
                    context.stroke(path, with: .color(.white.opacity(0.95)), lineWidth: 2.6)
                    context.stroke(path, with: .color(CompanionHomeStyle.ink.opacity(0.88)), lineWidth: 1.2)
                }
            }
            .frame(width: size.width, height: size.height)
            .background(reduceTransparency ? CompanionHomeStyle.paper : CompanionHomeStyle.paper.opacity(0.94), in: shape)
            .overlay(shape.strokeBorder(CompanionHomeStyle.line, lineWidth: 0.6))
            .clipShape(shape)
            .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
            .accessibilityHidden(true)
        }
    }

    private func draw(_ drawing: FootprintMapDay.Drawing, in context: inout GraphicsContext,
                      geometry: AtlasMiniMapGeometry) {
        for trail in drawing.trails where trail.coordinates.count > 1 {
            var path = Path()
            var started = false
            for coordinate in trail.coordinates {
                let p = geometry.point(coordinate)
                if started { path.addLine(to: p) } else { path.move(to: p); started = true }
            }
            context.stroke(path, with: .color(CompanionHomeStyle.ink.opacity(trail.isLatest ? 0.82 : 0.55)),
                           style: StrokeStyle(lineWidth: trail.isLatest ? 1.8 : 1.25,
                                              lineCap: .round, lineJoin: .round))
        }
        for point in drawing.isolatedPoints.prefix(96) {
            let p = geometry.point(point)
            context.fill(Path(ellipseIn: CGRect(x: p.x - 1.2, y: p.y - 1.2, width: 2.4, height: 2.4)),
                         with: .color(CompanionHomeStyle.ink.opacity(0.55)))
        }
        for stop in drawing.stops.prefix(96) {
            guard let coordinate = stop.coordinate else { continue }
            let p = geometry.point(coordinate)
            context.fill(Path(ellipseIn: CGRect(x: p.x - 2.2, y: p.y - 2.2, width: 4.4, height: 4.4)),
                         with: .color(.white.opacity(0.9)))
            context.fill(Path(ellipseIn: CGRect(x: p.x - 1.5, y: p.y - 1.5, width: 3, height: 3)),
                         with: .color(CompanionHomeStyle.ink))
        }
    }

    private func drawLocation(_ location: CLLocationCoordinate2D, in context: inout GraphicsContext,
                              geometry: AtlasMiniMapGeometry) {
        let raw = geometry.point(location)
        let p = CGPoint(x: min(max(raw.x, 5), size.width - 5),
                        y: min(max(raw.y, 5), size.height - 5))
        context.fill(Path(ellipseIn: CGRect(x: p.x - 5.5, y: p.y - 5.5, width: 11, height: 11)),
                     with: .color(.white.opacity(0.96)))
        context.fill(Path(ellipseIn: CGRect(x: p.x - 3.8, y: p.y - 3.8, width: 7.6, height: 7.6)),
                     with: .color(locationTint))
    }
}
