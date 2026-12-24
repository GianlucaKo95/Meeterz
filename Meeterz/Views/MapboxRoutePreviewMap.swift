import SwiftUI
import MapboxMaps

/// Kleine Karte der Routenvorschau in derselben Darstellung wie die große Karte (Satellit/Klassisch, hell/dunkel).
/// Vorher immer Apples Standardkarte – ein Stilbruch zur Satellitenkarte dahinter (25.12.). Flyover nutzt weiter
/// MapKit (RoutePreviewMap), weil Flyover selbst eine Apple-Karte ist.
struct MapboxRoutePreviewMap: View {
    let lines: [[CLLocationCoordinate2D]]
    var selected = 0
    let destination: CLLocationCoordinate2D
    var onSelect: ((Int) -> Void)? = nil

    @AppStorage("map.style") private var mapStyleKey = "satellite"
    @Environment(\.colorScheme) private var colorScheme
    @State private var viewport: Viewport = .idle

    /// Gewählte Route zuletzt zeichnen, damit sie oben liegt
    private var drawOrder: [Int] { lines.indices.filter { $0 != selected } + (lines.indices.contains(selected) ? [selected] : []) }

    var body: some View {
        MapReader { proxy in
            Map(viewport: $viewport) {
                Puck2D(bearing: .heading)
                ForEvery(drawOrder, id: \.self) { index in
                    // Nicht gewählte: helles, durchsichtiges Blau (15.12.)
                    PolylineAnnotation(id: "preview-\(index)", lineCoordinates: lines[index])
                        .lineColor(StyleColor(index == selected ? UIColor.systemBlue : UIColor.systemBlue.withAlphaComponent(0.4)))
                        .lineWidth(index == selected ? 6 : 5)
                        .lineJoin(.round)
                }
                MapViewAnnotation(coordinate: destination) {
                    Image(systemName: "mappin.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(Theme.ink, Theme.accent)
                }
                .allowOverlap(true)
            }
            .mapStyle(mapStyleKey == "classic"
                      ? .standard(lightPreset: colorScheme == .light ? .day : .night)
                      : .standardSatellite(lightPreset: colorScheme == .light ? .day : .night))
            .ornamentOptions(OrnamentOptions(scaleBar: ScaleBarViewOptions(visibility: .hidden),
                                             compass: CompassViewOptions(visibility: .hidden)))
            // Wie bei Apple Karten: Antippen einer Route wählt sie aus
            .onMapTapGesture { context in
                guard lines.count > 1, let onSelect, let map = proxy.map,
                      let index = nearestLine(to: context.point, map: map), index != selected else { return }
                onSelect(index)
            }
            .onAppear { fit(animated: false) }
            // Andere Route gewählt: zurück zur Gesamtübersicht (nach eigenem Verschieben/Zoomen)
            .onChange(of: selected) { fit(animated: true) }
        }
    }

    /// Welche Route liegt am Tippunkt (höchstens 28 pt daneben)? Gewählte zuerst prüfen, sie liegt oben.
    private func nearestLine(to point: CGPoint, map: MapboxMap) -> Int? {
        var best: (index: Int, distance: CGFloat)?
        for index in drawOrder.reversed() {
            let pts = lines[index].map { map.point(for: $0) }
            guard pts.count > 1 else { continue }
            var d = CGFloat.greatestFiniteMagnitude
            for i in 1..<pts.count { d = min(d, Self.distance(point, pts[i - 1], pts[i])) }
            if d < 28, d < (best?.distance ?? .greatestFiniteMagnitude) { best = (index, d) }
        }
        return best?.index
    }

    private static func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len = dx * dx + dy * dy
        guard len > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    private func fit(animated: Bool) {
        let all = lines.flatMap { $0 } + [destination]
        guard !all.isEmpty else { return }
        // Platz oben rechts für die Knöpfe (Favorit, Liste)
        let target = Viewport.overview(geometry: MultiPoint(all),
                                       geometryPadding: EdgeInsets(top: 40, leading: 30, bottom: 30, trailing: 70),
                                       maxZoom: 16)
        if animated { withViewportAnimation(.easeOut(duration: 0.4)) { viewport = target } } else { viewport = target }
    }
}
