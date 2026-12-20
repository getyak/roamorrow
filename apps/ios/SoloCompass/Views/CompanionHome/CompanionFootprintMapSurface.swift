import MapKit
import SwiftUI

struct CompanionFootprintMapSurface: View {
    let drawing: ProjectedFootprintDrawing
    let selectedID: UUID?
    let presentation: MapCoordinatePresentation
    let coordinateSpace: MapKitCoordinateSpace
    let location: CompanionMapLocation
    let showsLocation: Bool
    let onSelect: (UUID) -> Void
    let onPan: () -> Void
    let onSettle: (MapCameraUpdateContext) -> Void

    var body: some View {
        let fix = showsLocation ? location.fix : nil
        Map(position: Binding(get: { presentation.position }, set: { position in
            if presentation.updateDisplayedPosition(position) { onPan() }
        })) {
            CompanionMapUserLocation(isVisible: showsLocation, fix: fix, coordinateSpace: coordinateSpace)
            FootprintMapContent(drawing: drawing, selectedID: selectedID, title: FootprintText.title,
                                selectionHint: "showOnMap", select: onSelect)
        }
        .mapStyle(MapStyleChoice.standard.mapStyle)
        .accessibilityIdentifier("companion.map.footprintLayer")
        #if DEBUG
        .accessibilityValue(Text(verbatim: String(drawing.trails.count)))
        #endif
        .onMapCameraChange(frequency: .onEnd, onSettle)
    }
}
