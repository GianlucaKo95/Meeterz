import Foundation
import UIKit
import CarPlay
import MapboxDirections
import MapboxNavigationCore
import Turf

/// Unfälle, Sperrungen und schwere Staus voraus melden (wie Google Maps), einmal je Ereignis.
///
/// Die Daten liefert Mapbox mit der Route (`RouteProgress.upcomingRouteAlerts`, Entfernung vom aktuellen Standort);
/// die App hat sie bisher nur für die Farbe der Route genutzt. Gemeldet wird nur, was den Fahrer wirklich betrifft:
/// Unfall, Sperrung, liegengebliebenes Fahrzeug, Gefahr, schwerer Stau, Baustelle mit gesperrten Fahrstreifen.
@MainActor
final class IncidentWatcher {
    static let shared = IncidentWatcher()

    private var announced: Set<String> = []
    /// Angesagte Stellen: Art, Anfang, Reichweite – Mapbox teilt eine große Baustelle in mehrere Meldungen (27.12.: 3–4
    /// Ansagen bei 6, 5,7 und 5,3 km); in Metern um den Anfang statt entlang der Route, damit es Neuberechnungen übersteht
    private var covered: [(kind: String, at: CLLocationCoordinate2D, reach: Double)] = []
    /// Gleiche Art binnen dieser Strecke um eine schon angesagte Stelle (plus deren Länge): nicht noch einmal
    private static let sameSpot: Double = 2_000

    func reset() { announced = []; covered = [] }

    func check(_ progress: RouteProgress) {
        for alert in progress.upcomingRouteAlerts {
            guard case .incident(let incident?) = alert.roadObject.kind,
                  !announced.contains(incident.identifier),
                  let message = Self.message(incident, length: alert.roadObject.length) else { continue }
            let distance = alert.distanceToStart
            // Sperrungen früh (bis 15 km), sonst bis 6 km; unter 300 m ist es zu spät für einen Hinweis
            let horizon: Double = message.closure ? 15_000 : 6_000
            guard distance > 300, distance < horizon else {
                if distance <= 300 { announced.insert(incident.identifier) }
                continue
            }
            let start = progress.route.shape?.coordinateFromStart(distance: progress.distanceTraveled + distance)
            if let start, covered.contains(where: { $0.kind == message.title && $0.at.distance(to: start) <= $0.reach }) {
                announced.insert(incident.identifier)
                // Kette verlängern: die nächste Teilmeldung derselben Baustelle hängt an dieser
                covered.append((message.title, start, max(Self.sameSpot, (alert.roadObject.length ?? 0) + Self.sameSpot / 2)))
                Diag.log("Verkehrsmeldung zusammengefasst (gleiche \(message.title)): \(ActivityFormat.distance(distance))")
                continue
            }
            let title = String(localized: "\(message.title) in \(ActivityFormat.distance(distance))")
            if present(title: title, subtitle: message.subtitle, symbol: message.symbol) {
                announced.insert(incident.identifier)
                if let start {
                    covered.append((message.title, start, max(Self.sameSpot, (alert.roadObject.length ?? 0) + Self.sameSpot / 2)))
                }
                Diag.log("Verkehrsmeldung: \(title)\(message.subtitle.map { " – \($0)" } ?? "")")
                MeeterzSpeechSynthesizer.shared.announce(String(localized: "Achtung, \(message.title) in \(VoiceCatalog.language == "de" ? Self.spoken(distance) : ActivityFormat.distance(distance))."))
            }
            return   // höchstens eine Meldung auf einmal
        }
    }

    /// Von Fahrern gemeldete Gefahr voraus (HazardStore): Hinweis und Ansage wie bei Verkehrsmeldungen
    func announceReported(title: String, subtitle: String, symbol: String, distance: Double) {
        let text = String(localized: "\(title) in \(ActivityFormat.distance(distance))")
        guard present(title: text, subtitle: subtitle, symbol: symbol) else { return }
        Diag.log("Gemeldete Gefahr: \(text)")
        MeeterzSpeechSynthesizer.shared.announce(String(localized: "Achtung, \(title) in \(VoiceCatalog.language == "de" ? Self.spoken(distance) : ActivityFormat.distance(distance))."))
    }

    /// Hinweis in CarPlay (über die Warteschlange), ohne CarPlay auf dem iPhone. Gibt zurück, ob er erschien.
    private func present(title: String, subtitle: String?, symbol: String) -> Bool {
        let carPlay = CarPlayController.shared
        guard carPlay.isConnected else {
            AppModel.shared.show([title, subtitle].compactMap { $0 }.joined(separator: " – "), isError: false)
            return true
        }
        let ok = CPAlertAction(title: "OK", style: .cancel) { _ in }
        let alert = CPNavigationAlert(titleVariants: [title], subtitleVariants: subtitle.map { [$0] },
                                      image: UIImage(systemName: symbol), primaryAction: ok, secondaryAction: nil,
                                      duration: 10)
        return CarPlayUI.shared.alert(alert, priority: .high)   // Gefahr vor anderen Hinweisen
    }

    struct Message {
        let title: String
        let subtitle: String?
        let symbol: String
        let closure: Bool
    }

    /// Was melden – und wie? nil = nicht melden
    static func message(_ incident: Incident, length: Double?) -> Message? {
        let road = incident.affectedRoadNames?.first
        let lanes = incident.numberOfBlockedLanes ?? 0
        let lengthText = length.flatMap { $0 > 300 ? String(localized: "\(ActivityFormat.distance($0)) lang") : nil }
        let severe = incident.impact == .major || incident.impact == .critical
        if incident.roadIsClosed == true || incident.kind == .roadClosure {
            return Message(title: String(localized: "Sperrung"), subtitle: road.map { String(localized: "\($0) gesperrt") } ?? String(localized: "Straße gesperrt"),
                           symbol: "xmark.octagon.fill", closure: true)
        }
        switch incident.kind {
        case .accident:
            let detail = lanes > 0 ? String(localized: "\(lanes) Fahrstreifen blockiert") : road
            return Message(title: String(localized: "Unfall"), subtitle: detail, symbol: "car.side.rear.and.collision.and.car.side.front", closure: false)
        case .disabledVehicle:
            return Message(title: String(localized: "Liegengebliebenes Fahrzeug"), subtitle: road, symbol: "exclamationmark.triangle.fill", closure: false)
        case .roadHazard:
            return Message(title: String(localized: "Gefahr auf der Fahrbahn"), subtitle: road, symbol: "exclamationmark.triangle.fill", closure: false)
        case .congestion where severe:
            return Message(title: String(localized: "Stau"), subtitle: [lengthText, road].compactMap { $0 }.joined(separator: " · ").nilIfEmpty,
                           symbol: "car.2.fill", closure: false)
        case .construction where lanes > 0 || severe:
            return Message(title: String(localized: "Baustelle"), subtitle: lanes > 0 ? String(localized: "\(lanes) Fahrstreifen gesperrt") : road,
                           symbol: "cone.fill", closure: false)
        case .weather where severe:
            return Message(title: String(localized: "Wettergefahr"), subtitle: road, symbol: "cloud.bolt.rain.fill", closure: false)
        default:
            return nil
        }
    }

    /// „3 Kilometern“, „800 Metern“ – Dativ für die deutsche Ansage („Achtung, Stau in 3 Kilometern“).
    /// Nur für Deutsch; andere Sprachen nehmen Format.distance – daher bewusst nicht übersetzt.
    nonisolated static func spoken(_ meters: Double) -> String {
        if meters >= 1_000 {
            let km = (meters / 1_000).rounded()
            return km == 1 ? "einem Kilometer" : "\(Int(km)) Kilometern"
        }
        return "\(Int((meters / 100).rounded()) * 100) Metern"
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
