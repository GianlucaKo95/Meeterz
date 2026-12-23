import Foundation
import CoreLocation
import CarPlay
import MapboxNavigationCore

/// Parken am Ziel (wie Google Maps/Apple Karten): ~1,5 km vor dem Ziel Parkhäuser, Tiefgaragen und benannte Parkplätze
/// im Umkreis von 700 m aus OpenStreetMap anbieten. Gewählt wird das Parkhaus neues Ziel; die eigentliche Adresse bleibt
/// für den Fußweg danach (WalkOn). Einmal je Fahrt, nur im Auto. Wie Android ParkingOffer.
/// ponytail: OSM ohne Belegung – freie Plätze bräuchten Mobilithek-Abos auf die Parkdaten der Städte.
@MainActor
final class ParkingOffer {
    static let shared = ParkingOffer()

    struct Lot {
        let name: String
        let coordinate: CLLocationCoordinate2D
        let kind: String          // „Parkhaus“, „Tiefgarage“, „Parkplatz“
        let fee: Bool?
        let toDestination: Double // Meter Luftlinie bis zum Ziel
    }

    private var offered = false
    func reset() { offered = false }

    /// Je Fortschritt der Navigation (alle 5 s)
    func check(_ progress: RouteProgress) {
        let nav = AppModel.shared.navigation
        guard !offered, nav.activeMode == .car, CarPlayController.shared.isConnected,
              progress.distanceRemaining < 1_500, progress.distanceRemaining > 300,
              let destination = nav.destination else { return }
        offered = true
        Task {
            let lots = await Self.lots(near: destination.coordinate)
            // Ziel ist selbst ein Parkplatz (oder liegt direkt daran): nichts anbieten
            guard let first = lots.first, first.toDestination > 60 else {
                Diag.log("Parken am Ziel: \(lots.isEmpty ? "nichts gefunden" : "Ziel ist selbst ein Parkplatz")")
                return
            }
            Diag.log("Parken am Ziel: \(lots.count) angeboten")
            CarPlayController.shared.offerParking(lots, destination: destination)
        }
    }

    /// Parkhäuser/Tiefgaragen und benannte, öffentliche Parkplätze, nach Entfernung zum Ziel (höchstens 6)
    static func lots(near c: CLLocationCoordinate2D) async -> [Lot] {
        let around = "around:700,\(c.latitude),\(c.longitude)"
        let query = "[out:json][timeout:8];(nwr(\(around))[\"amenity\"=\"parking\"][\"parking\"~\"multi-storey|underground\"];"
            + "nwr(\(around))[\"amenity\"=\"parking\"][\"name\"];);out tags center 40;"
        var comps = URLComponents(string: "https://overpass-api.de/api/interpreter")!
        comps.queryItems = [URLQueryItem(name: "data", value: query)]
        var request = URLRequest(url: comps.url!, timeoutInterval: 8)
        request.setValue("Meeterz/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let elements = root["elements"] as? [[String: Any]] else { return [] }
        return parse(elements, destination: c)
    }

    /// Overpass-Elemente → Parkplätze (getestet): nur öffentlich zugängliche, nach Entfernung zum Ziel
    static func parse(_ elements: [[String: Any]], destination c: CLLocationCoordinate2D) -> [Lot] {
        var lots: [Lot] = []
        for e in elements {
            let tags = e["tags"] as? [String: String] ?? [:]
            if let access = tags["access"], ["private", "no", "customers", "permit", "delivery"].contains(access) { continue }
            let point = (e["center"] as? [String: Any]) ?? e
            guard let lat = point["lat"] as? Double, let lng = point["lon"] as? Double else { continue }
            let coord = CLLocationCoordinate2D(latitude: lat, longitude: lng)
            let kind = switch tags["parking"] {
            case "multi-storey": String(localized: "Parkhaus")
            case "underground": String(localized: "Tiefgarage")
            default: String(localized: "Parkplatz")
            }
            let fee: Bool? = tags["fee"].map { $0 != "no" }
            let lot = Lot(name: tags["name"] ?? kind, coordinate: coord, kind: kind, fee: fee, toDestination: coord.distance(to: c))
            // Dasselbe Parkhaus als Gebäude und Fläche: nur einmal
            if lots.contains(where: { $0.coordinate.distance(to: coord) < 40 }) { continue }
            lots.append(lot)
        }
        return Array(lots.sorted { $0.toDestination < $1.toDestination }.prefix(6))
    }
}

extension CarPlayController {
    /// „Parken in der Nähe von X?“ – „Zeigen“ öffnet die Liste, Auswahl wird neues Ziel
    func offerParking(_ lots: [ParkingOffer.Lot], destination: Place) {
        guard let template = alertTemplate, template.currentNavigationAlert == nil else { return }
        let alert = CPNavigationAlert(
            titleVariants: [String(localized: "Parken in der Nähe von \(destination.name)?")],
            subtitleVariants: [String(localized: "\(lots.count) Parkmöglichkeiten bis \(ActivityFormat.distance(lots.last!.toDestination)) vom Ziel")],
            image: UIImage(systemName: "parkingsign.circle.fill"),
            primaryAction: CPAlertAction(title: String(localized: "Zeigen"), style: .default) { [weak self] _ in
                MainActor.assumeIsolated { self?.showParking(lots, destination: destination) }
            },
            secondaryAction: CPAlertAction(title: String(localized: "Nein"), style: .cancel) { _ in },
            duration: 15)
        CarPlayUI.shared.alert(alert, priority: .low)
    }

    private func showParking(_ lots: [ParkingOffer.Lot], destination: Place) {
        let items: [CPListItem] = lots.map { lot in
            let detail = [lot.kind, String(localized: "\(ActivityFormat.distance(lot.toDestination)) zum Ziel"),
                          lot.fee.map { $0 ? String(localized: "kostenpflichtig") : String(localized: "kostenlos") }]
            let item = CPListItem(text: lot.name, detailText: detail.compactMap { $0 }.joined(separator: " · "),
                                  image: UIImage(systemName: "parkingsign"))
            item.handler = { _, done in
                Task { @MainActor in
                    await AppModel.shared.navigation.parkInstead(lot, destination: destination)
                    CarPlayUI.shared.pop(animated: true)
                    done()
                }
            }
            return item
        }
        CarPlayUI.shared.push(CPListTemplate(title: String(localized: "Parken"), sections: [CPListSection(items: items)]), animated: true)
    }
}
