import MapKit
import SwiftUI
import UIKit

/// The same portrait composition is used for preview and for the exported bitmap.
struct FootprintPostcard: View {
    let title: String
    let dateLabel: String
    let note: String
    let content: FootprintPostcardContent
    let photo: UIImage?
    let basemap: [FootprintPostcardMapFeature]

    static let size = CGSize(width: 360, height: 450)

    static let paper = FootprintPaperMap.paper
    static let ink = FootprintPaperMap.ink
    fileprivate static let blue = Color(red: 0.55, green: 0.72, blue: 0.74)
    fileprivate static let coral = Color(red: 0.77, green: 0.41, blue: 0.26)
    fileprivate static let mustard = Color(red: 0.76, green: 0.55, blue: 0.25)
    fileprivate static let park = Color(red: 0.57, green: 0.70, blue: 0.52)

    private var hasMap: Bool { content.viewport != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            masthead
                .frame(height: 74)
            centerpiece
                .frame(height: 210)
                .clipShape(.rect(cornerRadius: 3))
            details
                .frame(maxHeight: .infinity)
            colophon
        }
        .padding(20)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Self.paper)
        .foregroundStyle(Self.ink)
        .overlay {
            Rectangle().strokeBorder(Self.ink.opacity(0.32), lineWidth: 0.75).padding(8)
        }
        .environment(\.colorScheme, .light)
        .environment(\.dynamicTypeSize, .medium)
    }

    private var masthead: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                Text(dateLabel)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
                Rectangle().fill(Self.ink.opacity(0.28)).frame(height: 0.5)
            }
            Text(title)
                .font(.system(size: 42, weight: .semibold, design: .serif))
                .tracking(-1)
                .lineLimit(1)
                .minimumScaleFactor(0.36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    @ViewBuilder private var centerpiece: some View {
        if !hasMap, let photo {
            GeometryReader { geometry in
                Image(uiImage: photo)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
            }
        } else {
            FootprintPostcardMap(content: content, basemap: basemap)
        }
    }

    private var details: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(content.stops.prefix(3).enumerated()), id: \.element.id) { offset, stop in
                    HStack(spacing: 6) {
                        Text(verbatim: "\(offset + 1)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .frame(width: 15, height: 15)
                            .foregroundStyle(Self.paper)
                            .background(Self.ink, in: Circle())
                        Text(FootprintText.title(stop))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        if let duration = stopDuration(stop) {
                            Text(duration)
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Self.ink.opacity(0.72))
                                .fixedSize()
                        }
                    }
                }
                if !note.isEmpty {
                    Text(note)
                        .font(.system(size: content.stops.isEmpty ? 19 : 11, weight: .medium, design: .serif))
                        .lineLimit(content.stops.isEmpty ? 3 : 2)
                        .minimumScaleFactor(0.8)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let photo, hasMap {
                Image(uiImage: photo)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 111, height: 76)
                    .clipped()
                    .padding(3)
                    .background(.white.opacity(0.65))
                    .overlay(Rectangle().strokeBorder(Self.ink.opacity(0.5), lineWidth: 0.5))
            }
        }
        .padding(.vertical, 4)
    }

    private func stopDuration(_ stop: FootprintEntry) -> String? {
        guard let minutes = stop.displayedMinutes else { return nil }
        let time = Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return String.localizedStringWithFormat(FootprintText.text("estimatedDuration"), time)
    }

    private var colophon: some View {
        VStack(alignment: .leading, spacing: 4) {
            Rectangle().fill(Self.ink.opacity(0.48)).frame(height: 0.5)
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: "Roamorrow")
                        .font(.system(size: 12, weight: .black, design: .serif))
                    Text(verbatim: "roamorrow.com")
                        .font(.system(size: 7, weight: .medium, design: .monospaced))
                }
                if !basemap.isEmpty {
                    Text(verbatim: "© OpenStreetMap contributors · osm.org/copyright\nOpenFreeMap · © OpenMapTiles")
                        .font(.system(size: 7, weight: .medium))
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Spacer()
                }
            }
        }
    }

    @MainActor
    func image() -> UIImage? {
        let renderer = ImageRenderer(content: self)
        renderer.proposedSize = ProposedViewSize(Self.size)
        renderer.scale = 3
        renderer.isOpaque = true
        return renderer.uiImage
    }
}

private struct FootprintPostcardMap: View {
    let content: FootprintPostcardContent
    let basemap: [FootprintPostcardMapFeature]

    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            let darkField = basemap.isEmpty
            FootprintPaperMap.drawField(in: context, size: size, dark: darkField)
            guard let viewport = content.viewport else { return }
            var clipped = context
            clipped.clip(to: Path(rect))
            for feature in basemap { draw(feature, in: clipped, viewport: viewport, size: size) }
            for leg in content.illustratedLegs {
                let path = FootprintPaperMap.trail(leg.coordinates, viewport: viewport, in: rect)
                let outline = darkField ? FootprintPaperMap.sea : FootprintPostcard.paper
                let routeInk = FootprintReplayStyle.mapInk(leg.activity, dark: darkField)
                clipped.stroke(path, with: .color(outline), style: .init(lineWidth: 6, lineCap: .round, lineJoin: .round))
                clipped.stroke(path, with: .color(routeInk), style: .init(
                    lineWidth: 2.85, lineCap: .round, lineJoin: .round, dash: FootprintReplayStyle.dash(leg.activity)
                ))
            }
            drawStops(in: clipped, viewport: viewport, size: size, dark: darkField)
        }
    }

    private func drawStops(in context: GraphicsContext, viewport: FootprintPostcardViewport, size: CGSize, dark: Bool) {
        let surface = dark ? FootprintPaperMap.sea : FootprintPostcard.paper
        let marker = dark ? FootprintPostcard.paper : FootprintPostcard.ink
        let safeBounds = CGRect(origin: .zero, size: size).insetBy(dx: 13, dy: 13)
        let offsets: [(CGFloat, CGFloat)] = [(0, -13), (0, 13), (16, 0), (-16, 0), (0, -29), (0, 29)]
        var occupied: [CGRect] = []
        for (offset, entry) in content.stops.prefix(3).enumerated() {
            guard let coordinate = entry.coordinate else { continue }
            let point = viewport.position(MKMapPoint(coordinate), in: size)
            let center = offsets.map { CGPoint(x: point.x + $0.0, y: point.y + $0.1) }
                .first { center in
                    safeBounds.contains(center) && !occupied.contains { $0.contains(center) }
                } ?? point
            let badge = CGRect(x: center.x - 9, y: center.y - 9, width: 18, height: 18)
            occupied.append(badge.insetBy(dx: -9, dy: -9))
            var leader = Path()
            leader.move(to: point)
            leader.addLine(to: center)
            context.stroke(leader, with: .color(marker), lineWidth: 1.25)
            context.fill(Path(ellipseIn: badge.insetBy(dx: -2, dy: -2)), with: .color(surface))
            context.fill(Path(ellipseIn: badge), with: .color(marker))
            let number = Text(verbatim: "\(offset + 1)").font(.system(size: 10, weight: .bold, design: .monospaced))
            context.draw(number.foregroundColor(surface), at: center)
        }
    }

    private func draw(_ feature: FootprintPostcardMapFeature, in drawing: GraphicsContext,
                      viewport: FootprintPostcardViewport, size: CGSize) {
        let corner = viewport.position(feature.tile.origin, in: size)
        let width = feature.tile.width * size.width / viewport.span
        let tileRect = CGRect(origin: corner, size: CGSize(width: width, height: width))
        guard tileRect.intersects(CGRect(origin: .zero, size: size)) else { return }
        var context = drawing
        context.clip(to: Path(tileRect))
        let rings = feature.paths.map { ring in ring.map { viewport.position($0, in: size) } }
        var path = Path()
        for points in rings where points.count > 1 {
            path.addLines(points)
            if feature.layer != .roads { path.closeSubpath() }
        }
        switch feature.layer {
        case .water:
            context.fill(path, with: .color(FootprintPostcard.blue.opacity(0.91)), style: .init(eoFill: true))
        case .park:
            context.fill(path, with: .color(FootprintPostcard.park.opacity(0.69)), style: .init(eoFill: true))
        case .roads:
            context.stroke(path, with: .color(.white.opacity(0.56)), lineWidth: 1.25)
        case .building:
            drawBuildings(rings, path: path, in: context)
        case .settlement, .fields, .meadow, .woods, .sand, .waterway, .landmark, .place:
            break // The print style only requests the four original layers.
        }
    }

    private func drawBuildings(_ rings: [[CGPoint]], path: Path, in context: GraphicsContext) {
        let clay = Color(red: 0.78, green: 0.65, blue: 0.46)
        context.fill(path, with: .color(clay.opacity(0.19)), style: .init(eoFill: true))
        let colors = [FootprintPostcard.coral, FootprintPostcard.mustard, FootprintPostcard.ink]
        var cutouts = context
        cutouts.clip(to: path, style: .init(eoFill: true))
        for points in rings {
            guard let first = points.first, points.count > 2 else { continue }
            let area = zip(points, points.dropFirst() + [first]).reduce(CGFloat.zero) { area, edge in
                area + edge.0.x * edge.1.y - edge.1.x * edge.0.y
            }
            // Vector-tile exterior rings are clockwise in screen coordinates.
            // Leave smaller buildings and any courtyards in the quiet base layer.
            guard area > 68 else { continue }
            let seed = Int(exactly: abs(floor(first.x) * 13 + floor(first.y) * 31)) ?? 0
            var shape = Path()
            shape.addLines(points)
            shape.closeSubpath()
            cutouts.fill(shape, with: .color(colors[seed % colors.count].opacity(0.34)))
        }
    }
}

/// A paper-chart backdrop. These waves are decorative and contain no location data.
enum FootprintPaperMap {
    // roughMaps Paper cut-outs, MIT (see Resources/Postcard/roughMaps-LICENSE.txt).
    static let paper = Color(red: 244.0 / 255, green: 236.0 / 255, blue: 216.0 / 255)
    static let ink = Color(red: 0.12, green: 0.22, blue: 0.17)
    static let sea = Color(red: 0.09, green: 0.25, blue: 0.21)
    static let deepJade = Color(red: 0.05, green: 0.18, blue: 0.15)
    static let mint = Color(red: 0.61, green: 0.87, blue: 0.74)
    static let clay = Color(red: 0.99, green: 0.65, blue: 0.43)
    static let gold = Color(red: 0.99, green: 0.82, blue: 0.54)

    static func position(_ coordinate: CLLocationCoordinate2D, viewport: FootprintPostcardViewport,
                         in frame: CGRect) -> CGPoint {
        let point = viewport.position(MKMapPoint(coordinate), in: frame.size)
        return CGPoint(x: point.x + frame.minX, y: point.y + frame.minY)
    }

    static func trail(_ coordinates: [CLLocationCoordinate2D], viewport: FootprintPostcardViewport,
                      in frame: CGRect) -> Path {
        var path = Path()
        guard let first = coordinates.first else { return path }
        var previous = position(first, viewport: viewport, in: frame)
        let world = CGFloat(MKMapSize.world.width / viewport.span) * frame.width
        path.move(to: previous)
        for coordinate in coordinates.dropFirst() {
            let next = position(coordinate, viewport: viewport, in: frame)
            let delta = next.x - previous.x
            if abs(delta) > world / 2 {
                let wrap = delta > 0 ? world : -world
                path.addLine(to: CGPoint(x: next.x - wrap, y: next.y))
                path.move(to: CGPoint(x: previous.x + wrap, y: previous.y))
            }
            path.addLine(to: next)
            previous = next
        }
        return path
    }

    static func drawField(in context: GraphicsContext, size: CGSize, dark: Bool) {
        let rect = CGRect(origin: .zero, size: size)
        context.fill(Path(rect), with: .color(dark ? sea : paper))
        let ink = dark ? mint : Self.ink
        var waves = Path()
        for row in stride(from: -30.0, through: size.height + 35, by: 14) {
            for x in stride(from: 0.0, through: size.width + 12, by: 12) {
                let y = row + 16 * sin(x / 53 + row / 97) + 9 * cos(x / 82 - row / 45) + x * 0.08
                if x == 0 { waves.move(to: CGPoint(x: x, y: y)) }
                else { waves.addLine(to: CGPoint(x: x, y: y)) }
            }
        }
        var clipped = context
        clipped.clip(to: Path(rect))
        clipped.stroke(waves, with: .color(ink.opacity(dark ? 0.18 : 0.10)), lineWidth: 0.64)
        var grid = Path()
        for row in stride(from: 9.0, to: size.height, by: 18) {
            for column in stride(from: 9.0, to: size.width, by: 18) {
                grid.addEllipse(in: CGRect(x: column, y: row, width: 0.8, height: 0.8))
            }
        }
        clipped.fill(grid, with: .color(ink.opacity(dark ? 0.29 : 0.18)))
    }
}
