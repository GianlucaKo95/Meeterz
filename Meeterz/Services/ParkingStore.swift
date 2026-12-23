import Foundation
import CoreLocation
import Observation
import SwiftUI
import UIKit

/// Parkplatz merken: Beim Trennen von CarPlay wird die Position gespeichert (nur auf dem Gerät).
@MainActor @Observable
final class ParkingStore {
    struct Spot: Codable, Equatable {
        let lat: Double
        let lng: Double
        let date: Date
        var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lng) }
        var place: Place { Place(id: "parked-car", name: String(localized: "Dein Auto"), address: nil, coordinate: coordinate) }
    }

    private(set) var spot: Spot? = ParkingStore.load()

    private static func load() -> Spot? {
        guard UserDefaults.standard.bool(forKey: "parking.enabled"),
              let data = UserDefaults.standard.data(forKey: "parking.spot") else { return nil }
        return try? JSONDecoder().decode(Spot.self, from: data)
    }

    /// Startet iOS die App im Hintergrund, solange das iPhone gesperrt ist (laut Protokoll oft, z. B. nachts oder beim
    /// Einsteigen), liefert UserDefaults teils noch nichts – der Platz blieb dann für die ganze Laufzeit leer und das
    /// Auto „verschwand“ (18.11.). Darum nach dem Entsperren und beim Öffnen der App nachladen.
    init() {
        if spot == nil, !UIApplication.shared.isProtectedDataAvailable {
            Diag.log("Parkplatz: Daten beim Start gesperrt – lade nach dem Entsperren nach")
        }
        NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadIfMissing() }
        }
    }

    func reloadIfMissing() {
        ParkingDetector.shared.start()   // war beim gesperrten Start evtl. „aus“ gelesen; startet nur einmal
        guard spot == nil, let loaded = Self.load() else { return }
        spot = loaded
        Diag.log("Parkplatz nachgeladen (war beim Start nicht lesbar)")
    }

    /// Einstellung „Geparktes Auto merken“ (Standard: aus)
    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "parking.enabled") }
        set {
            UserDefaults.standard.set(newValue, forKey: "parking.enabled")
            if !newValue { AppModel.shared.parking.clear(); ParkingDetector.shared.stop() }   // aus: Platz verwerfen
            else { ParkingDetector.shared.start() }
        }
    }

    /// Nur speichern, wenn eingeschaltet und der Standort frisch und genau genug ist
    func save(_ location: CLLocation, source: String = String(localized: "CarPlay")) {
        guard Self.enabled else { return }
        // Schon ein frischer Platz ganz in der Nähe (z. B. CarPlay-Trennen und Bewegung erkennen dasselbe Parken)?
        if let spot, Date().timeIntervalSince(spot.date) < 10 * 60,
           spot.coordinate.distance(to: location.coordinate) < 150, source != "Auto" { return }
        guard Date().timeIntervalSince(location.timestamp) < 5 * 60, location.horizontalAccuracy < 100 else {
            Diag.log("Parkplatz nicht gemerkt: Standort zu alt oder ungenau")
            return
        }
        spot = Spot(lat: location.coordinate.latitude, lng: location.coordinate.longitude, date: Date())
        persist()
        Diag.log("Parkplatz gemerkt (\(source))")
        WalkOn.parked(at: location.coordinate)
    }

    func clear() {
        spot = nil
        persist()
    }

    private func persist() {
        if let spot, let data = try? JSONEncoder().encode(spot) {
            UserDefaults.standard.set(data, forKey: "parking.spot")
        } else {
            UserDefaults.standard.removeObject(forKey: "parking.spot")
        }
    }
}

/// Markierung „Dein Auto“ mit Menü: zu Fuß hin oder vergessen
struct ParkedCarMarker: View {
    @Environment(AppModel.self) private var app
    let spot: ParkingStore.Spot

    var body: some View {
        Menu {
            Button("Zu Fuß hinführen", systemImage: "figure.walk") {
                Task { await app.navigation.planRoute(to: spot.place, mode: .walk) }
            }
            Button("Parkplatz vergessen", systemImage: "trash", role: .destructive) { app.parking.clear() }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: "car.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Theme.ink)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Theme.accent))
                    .overlay(Circle().stroke(Theme.ink, lineWidth: 2))
                Text("Dein Auto · \(ActivityFormat.time(spot.date))")
                    .font(.caption2.bold())
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Theme.panel))
            }
        }
        .accessibilityLabel("Dein Auto")
    }
}
