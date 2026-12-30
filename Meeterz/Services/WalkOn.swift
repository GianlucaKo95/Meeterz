import Foundation
import CoreLocation
import UserNotifications

/// Fußweg nach dem Parken: Steht das Auto noch ein Stück vom Ziel entfernt (Parkhaus, Parkplatz um die Ecke),
/// bietet eine Mitteilung die Fußgänger-Führung für die letzten Meter an. Wie Android WalkOn.
@MainActor
enum WalkOn {
    private struct Target: Codable { let name: String; let lat: Double; let lng: Double; let at: Date }
    private static let key = "walkon.target"

    /// Neue Navigation: ein altes Ziel (abgebrochene Fahrt) darf keinen Fußweg mehr auslösen
    static func forget() { UserDefaults.standard.removeObject(forKey: key) }

    /// Neue Autofahrt: Endet die Route ein Stück vor dem Ziel (nur zu Fuß erreichbar, z. B. Fußgängerzone, Park),
    /// Ziel merken – dann kommt der Fußweg auch ohne Parkplatz-Vorschlag (30.12.)
    static func planned(to place: Place, routeEnd: CLLocationCoordinate2D?) {
        forget()
        guard let routeEnd, routeEnd.distance(to: place.coordinate) >= 100 else { return }
        Diag.log("Fußweg vorgemerkt: Route endet \(Int(routeEnd.distance(to: place.coordinate))) m vor \(place.name)")
        driving(to: place)
    }

    /// Parkplatz statt Ziel angesteuert (parkInstead): eigentliches Ziel für den Fußweg merken.
    /// Ohne Parkplatz-Vorschlag kein Fußweg – man parkt dort, wo man hin will (30.12.)
    static func driving(to place: Place) {
        let t = Target(name: place.name, lat: place.coordinate.latitude, lng: place.coordinate.longitude, at: Date())
        UserDefaults.standard.set(try? JSONEncoder().encode(t), forKey: key)
    }

    /// Parken erkannt (ParkingStore): ist das Ziel der letzten Fahrt noch 100 m bis 2 km entfernt, Fußweg anbieten
    static func parked(at spot: CLLocationCoordinate2D) {
        guard let data = UserDefaults.standard.data(forKey: key),
              let t = try? JSONDecoder().decode(Target.self, from: data) else { return }
        UserDefaults.standard.removeObject(forKey: key)   // nur einmal je Fahrt
        let target = CLLocationCoordinate2D(latitude: t.lat, longitude: t.lng)
        let meters = spot.distance(to: target)
        guard Date().timeIntervalSince(t.at) < 3 * 3600, meters >= 100, meters <= 2_000 else { return }
        let minutes = max(1, Int((meters * 1.3 / 80).rounded()))   // ~30 % Umweg, 80 m je Minute
        Diag.log("Fußweg angeboten: \(Int(meters)) m bis \(t.name)")
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Zu Fuß weiter zu \(t.name)")
        content.body = String(localized: "Noch \(Self.distanceText(meters)) · ca. \(minutes) Min. – antippen für den Fußweg")
        content.sound = .default
        content.userInfo = ["type": "walk", "name": t.name, "lat": t.lat, "lng": t.lng]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "walkon", content: content, trigger: nil))
    }

    /// Tipp auf die Mitteilung: Fußweg planen
    static func open(_ info: [AnyHashable: Any]) async {
        guard let lat = info["lat"] as? Double, let lng = info["lng"] as? Double else { return }
        let name = info["name"] as? String ?? String(localized: "Ziel")
        await AppModel.shared.navigation.planRoute(
            to: Place(id: "walk-\(lat),\(lng)", name: name, address: nil, coordinate: .init(latitude: lat, longitude: lng)), mode: .walk)
    }

    private static func distanceText(_ m: Double) -> String {
        m < 1000 ? "\(Int((m / 10).rounded()) * 10) m" : (m / 1000).formatted(.number.precision(.fractionLength(1))) + " km"
    }
}
