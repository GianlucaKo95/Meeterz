import SwiftUI
import MapKit

/// Straßenbild am Ziel (Apple Look Around): „Wie sieht der Eingang aus?“ – gezeigt an der Zufahrt der Adresse
/// (Entrances), damit man bei Hinterhöfen die Einfahrt sieht und nicht die Rückseite. Android: Mapillary.
@MainActor
enum LookAround {
    private static var scenes: [String: MKLookAroundScene?] = [:]

    private static func key(_ c: CLLocationCoordinate2D) -> String { String(format: "%.5f,%.5f", c.latitude, c.longitude) }

    /// Szene suchen (einmal je Ort); true, wenn es dort Bilder gibt
    static func load(at c: CLLocationCoordinate2D, address: String?) async -> Bool {
        let k = key(c)
        if let hit = scenes[k] { return hit != nil }
        let spot = await Entrances.access(for: c, address: address) ?? c
        let scene = try? await MKLookAroundSceneRequest(coordinate: spot).scene
        scenes[k] = scene
        return scene != nil
    }

    static func scene(at c: CLLocationCoordinate2D) -> MKLookAroundScene? { scenes[key(c)] ?? nil }
}

/// Vorschau zum Antippen (öffnet Look Around im Vollbild)
struct LookAroundCard: View {
    let coordinate: CLLocationCoordinate2D

    var body: some View {
        if let scene = LookAround.scene(at: coordinate) {
            LookAroundPreview(initialScene: scene, allowsNavigation: true, badgePosition: .bottomTrailing)
                .frame(height: 170)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("Straßenansicht")
        }
    }
}
