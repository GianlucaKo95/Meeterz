import Combine
import CoreLocation
import MapboxNavigationCore
import Turf

/// Live-Standort für Mapbox mit Plausibilitätsprüfung: Steht man (z. B. an der Ampel) und das GPS springt durch
/// Spiegelungen an Häusern um 20–50 m, hielt Mapbox das für „von der Route abgekommen“ und rechnete immer wieder neu
/// (21.11.). Ein Sprung, der schneller wäre als das Auto fährt, wird verworfen – die letzte gute Position gilt weiter.
/// Bleibt der neue Ort länger als 10 s bestehen, war es keine Störung, dann wird er übernommen.
/// Dazu: im Stand Position und Richtung fest (kein Vor- und Zurückkriechen), Messungen hinter der Fahrtrichtung und
/// Nachzügler verworfen (kein „rückwärts fahren“), langsam die letzte verlässliche Richtung.
@MainActor
final class SteadyLocation: NSObject, CLLocationManagerDelegate {
    static let shared = SteadyLocation()

    private let manager = CLLocationManager()
    private let locations = PassthroughSubject<CLLocation, Never>()
    private let headings = PassthroughSubject<CLHeading, Never>()
    private var accepted: CLLocation?
    private var heldSince: Date?

    override private init() {
        super.init()
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String], modes.contains("location") {
            manager.allowsBackgroundLocationUpdates = true
        }
        manager.delegate = self
    }

    /// Für `CoreConfig(locationSource: .custom(...))`
    static var client: LocationClient {
        LocationClient(
            locations: shared.locations.eraseToAnyPublisher(),
            headings: shared.headings.eraseToAnyPublisher(),
            startUpdatingLocation: { MainActor.assumeIsolated { shared.manager.startUpdatingLocation() } },
            stopUpdatingLocation: { MainActor.assumeIsolated { shared.manager.stopUpdatingLocation() } },
            startUpdatingHeading: { MainActor.assumeIsolated { shared.manager.startUpdatingHeading() } },
            stopUpdatingHeading: { MainActor.assumeIsolated { shared.manager.stopUpdatingHeading() } }
        )
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        MainActor.assumeIsolated { if let l = self.filtered(location) { self.locations.send(l) } }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        MainActor.assumeIsolated { self.headings.send(newHeading) }
    }

    /// Weiter als das Auto in der Zeit fahren kann (Tempo + 8 m/s Spielraum, mindestens 15 m) = Störung
    static func plausible(distance: CLLocationDistance, seconds: TimeInterval, speed: CLLocationSpeed) -> Bool {
        distance <= max(15, (max(speed, 0) + 8) * max(seconds, 0.5))
    }

    /// Unterschied zweier Richtungen in Grad (0–180)
    static func angle(_ a: CLLocationDirection, _ b: CLLocationDirection) -> CLLocationDirection {
        abs((a - b + 540).truncatingRemainder(dividingBy: 360) - 180)
    }

    /// Liegt der neue Ort hinter dem alten, obwohl man vorwärts fährt? (Richtung des Wegs gegen die Fahrtrichtung)
    static func behind(from last: CLLocationCoordinate2D, to new: CLLocationCoordinate2D, course: CLLocationDirection) -> Bool {
        let dLat = new.latitude - last.latitude
        let dLng = (new.longitude - last.longitude) * cos(last.latitude * .pi / 180)
        let bearing = (atan2(dLng, dLat) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        return angle(bearing, course) > 120
    }

    /// Letzte verlässliche Fahrtrichtung (aus einer Messung in Fahrt)
    private var goodCourse: CLLocationDirection?

    private func filtered(_ location: CLLocation) -> CLLocation? {
        guard location.horizontalAccuracy >= 0 else { return tunnelTimer == nil ? location : nil }   // ungültig
        switch tunnelFiltered(location) {
        case .normal: break
        case .emit(let l): return l
        case .suppress: return nil
        }
        // Richtung merken, sobald sie sicher ist. Vorher erst ab 11 km/h: Beim Wenden (langsam) blieb der Pfeil in der
        // alten Richtung stehen, bis man wieder schneller war (09.12.). Jetzt ab ~5 km/h, wenn das GPS die Richtung
        // genau kennt – und sonst aus der Bewegung selbst (≥ 6 m zwischen zwei genauen Messungen).
        if location.speed >= 1.5, location.course >= 0, location.courseAccuracy >= 0, location.courseAccuracy <= 20 {
            goodCourse = location.course
        } else if location.speed >= 1, location.horizontalAccuracy <= 10, let last = accepted, last.horizontalAccuracy <= 10,
                  location.timestamp > last.timestamp, location.distance(from: last) >= 6 {
            goodCourse = last.coordinate.direction(to: location.coordinate)
        }
        guard let last = accepted else {
            accepted = location
            return location
        }
        // Nachzügler (älter als die letzte Messung) nie verwenden – sie ließen den Pfeil zurückspringen
        guard location.timestamp > last.timestamp else { return held(last, now: location, standing: false) }
        let distance = location.distance(from: last)
        let seconds = location.timestamp.timeIntervalSince(last.timestamp)
        let tooLong = heldSince.map { Date().timeIntervalSince($0) > 10 } ?? false

        // Stillstand (an der Ampel): Position und Richtung festhalten, Tempo 0 – sonst kroch der Pfeil durch das
        // Rauschen vor und zurück und drehte sich (21.11.: „rollt weiter und dann wieder zurück“)
        if location.speed >= 0, location.speed < 0.8, distance < 25, !tooLong {
            return held(last, now: location, standing: true)
        }
        var reason: String?
        if !Self.plausible(distance: distance, seconds: seconds, speed: location.speed) {
            reason = "Sprung"
        } else if location.speed >= 3, distance > 10, let course = goodCourse,
                  Self.behind(from: last.coordinate, to: location.coordinate, course: course) {
            // Vorwärts unterwegs, aber die Messung liegt hinter der letzten: wirkte wie rückwärts fahren
            reason = "rückwärts"
        }
        // Eine Störung ist ein Ausreißer – ein echter neuer Weg (gewendet, anders abgebogen) setzt sich fort. Drei
        // verworfene Messungen in Folge, die untereinander zusammenpassen (glaubhafte Abstände, gleiche Richtung),
        // sind darum kein Fehler mehr: übernehmen nach ~2 s statt erst nach 10 s (09.12.: Wenden wurde zu spät erkannt,
        // dann kam der Ort mit einem Satz und Mapbox rechnete neu).
        let confirmed = reason != nil && !tooLong && confirmedTrack(location)
        if reason == nil || tooLong || confirmed {
            if tooLong { Diag.log("GPS: neuer Ort nach 10 s übernommen (\(Int(distance)) m)") }
            if confirmed {
                Diag.log("GPS: neuer Weg bestätigt (3 Messungen in Folge, \(Int(distance)) m)")
                if let course = trackCourse { goodCourse = course }
            }
            heldSince = nil
            candidates = []
            accepted = location
            return withSteadyCourse(location)
        }
        if heldSince == nil {
            heldSince = Date()
            Diag.log("GPS-\(reason!) verworfen: \(Int(distance)) m in \(String(format: "%.1f", seconds)) s bei \(Int(max(location.speed, 0) * 3.6)) km/h (±\(Int(location.horizontalAccuracy)) m)")
        }
        return held(last, now: location, standing: false)
    }

    // MARK: Tunnel (09.12.)
    //
    // Im Tunnel gibt es kein Satellitensignal – das iPhone meldet dann alte oder springende Orte mit Tempo 0. Der Filter
    // hielt die letzte Position mit Tempo 0 fest (Mapbox dachte, man steht), nach 10 s wurde ein 250 m entfernter
    // Fehl-Ort übernommen und Mapbox rechnete mehrfach neu (A 44, 09.12. 17:34). Darum: Liegt auf der Route ein Tunnel
    // und das Signal bricht ein, fahren wir mit dem letzten verlässlichen Tempo die Route entlang weiter
    // (Koppelnavigation), bis wieder ein guter Ort kommt. Wie Apple Karten im Elbtunnel.

    private var tunnelTimer: Timer?
    private var tunnelStart: (traveled: CLLocationDistance, at: Date, speed: CLLocationSpeed, shape: LineString)?
    /// Letztes verlässliches Tempo (gute Genauigkeit, in Fahrt)
    private var goodSpeed: (speed: CLLocationSpeed, at: Date)?

    private enum TunnelResult { case normal, emit(CLLocation), suppress }

    private func tunnelFiltered(_ location: CLLocation) -> TunnelResult {
        let good = location.horizontalAccuracy <= 25 && location.speed >= 0
        if tunnelTimer != nil {
            // Wieder Empfang: guter Ort in Fahrt beendet die Koppelnavigation – direkt übernehmen, ohne Sprungprüfung
            guard good, location.speed > 2 else { return .suppress }
            endTunnel("wieder Empfang (±\(Int(location.horizontalAccuracy)) m)")
            accepted = location
            heldSince = nil
            return .emit(location)
        }
        if good, location.speed > 5 { goodSpeed = (location.speed, location.timestamp) }
        // Signal weg: schlechte Genauigkeit oder plötzlich „steht“ man, obwohl man eben noch fuhr
        let lost = location.horizontalAccuracy > 40 || (location.speed >= 0 && location.speed < 1 && (goodSpeed?.speed ?? 0) > 8)
        guard lost, let speed = goodSpeed, Date().timeIntervalSince(speed.at) < 20, inTunnel() else { return .normal }
        startTunnel(speed: speed.speed)
        return tunnelTimer == nil ? .normal : .suppress
    }

    private var progress: RouteProgress? {
        navigationProvider.mapboxNavigation.navigation().currentRouteProgress?.routeProgress
    }

    /// Im Tunnel der Route oder höchstens 150 m davor
    private func inTunnel() -> Bool {
        progress?.upcomingRouteAlerts.contains { alert in
            guard case .tunnel = alert.roadObject.kind else { return false }
            return alert.distanceToStart < 150 && alert.distanceToStart + (alert.roadObject.length ?? 0) > -50
        } == true
    }

    private func startTunnel(speed: CLLocationSpeed) {
        guard let progress, let shape = progress.route.shape else { return }
        tunnelStart = (progress.distanceTraveled, Date(), speed, shape)
        Diag.log("Tunnel: kein Empfang – fahre mit \(Int(speed * 3.6)) km/h auf der Route weiter")
        tunnelTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tunnelTick() }
        }
    }

    private func tunnelTick() {
        guard let start = tunnelStart else { return endTunnel("ohne Route") }
        let elapsed = Date().timeIntervalSince(start.at)
        // Spätestens nach dem Tunnel (+ 30 s) oder 15 Min. wieder dem GPS glauben
        if elapsed > 15 * 60 { return endTunnel("nach 15 Min.") }
        if elapsed > 30, !inTunnel() { return endTunnel("Tunnel zu Ende") }
        let distance = start.traveled + start.speed * elapsed
        guard let here = start.shape.coordinateFromStart(distance: distance),
              let ahead = start.shape.coordinateFromStart(distance: distance + 10) else { return endTunnel("Routenende") }
        let location = CLLocation(coordinate: here, altitude: accepted?.altitude ?? 0, horizontalAccuracy: 8,
                                  verticalAccuracy: -1, course: here.direction(to: ahead), courseAccuracy: 5,
                                  speed: start.speed, speedAccuracy: 1, timestamp: Date())
        accepted = location
        locations.send(location)
    }

    private func endTunnel(_ why: String) {
        guard tunnelTimer != nil else { return }
        tunnelTimer?.invalidate()
        tunnelTimer = nil
        tunnelStart = nil
        goodSpeed = nil
        Diag.log("Tunnel: Koppelnavigation beendet (\(why))")
    }

    // MARK: Bestätigter neuer Weg

    private var candidates: [CLLocation] = []
    /// Richtung der bestätigten Spur (für den Pfeil gleich nach dem Wenden)
    private var trackCourse: CLLocationDirection?

    private func confirmedTrack(_ location: CLLocation) -> Bool {
        candidates = (candidates + [location]).filter { location.timestamp.timeIntervalSince($0.timestamp) < 8 }.suffix(3)
        trackCourse = nil
        guard candidates.count == 3, candidates.allSatisfy({ $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 30 })
        else { return false }
        let (a, b, c) = (candidates[0], candidates[1], candidates[2])
        let ab = b.distance(from: a), bc = c.distance(from: b)
        let speed = max(c.speed, 0)
        guard Self.plausible(distance: ab, seconds: b.timestamp.timeIntervalSince(a.timestamp), speed: speed),
              Self.plausible(distance: bc, seconds: c.timestamp.timeIntervalSince(b.timestamp), speed: speed) else { return false }
        // In Fahrt: beide Schritte in dieselbe Richtung (± 45°) – Rauschen springt hin und her
        if speed >= 3 {
            guard ab > 3, bc > 3 else { return false }
            let d1 = a.coordinate.direction(to: b.coordinate), d2 = b.coordinate.direction(to: c.coordinate)
            guard Self.angle(d1, d2) <= 45 else { return false }
            trackCourse = d2
        }
        return true
    }

    /// Langsam (unter 2 m/s) die letzte verlässliche Richtung statt der zufälligen GPS-Richtung
    private func withSteadyCourse(_ location: CLLocation) -> CLLocation {
        guard location.speed < 2, let course = goodCourse else { return location }
        return CLLocation(coordinate: location.coordinate, altitude: location.altitude,
                          horizontalAccuracy: location.horizontalAccuracy, verticalAccuracy: location.verticalAccuracy,
                          course: course, courseAccuracy: 10,
                          speed: location.speed, speedAccuracy: location.speedAccuracy, timestamp: location.timestamp)
    }

    /// Letzte gute Position mit aktueller Zeit (im Stand mit Tempo 0)
    private func held(_ last: CLLocation, now: CLLocation, standing: Bool) -> CLLocation {
        CLLocation(coordinate: last.coordinate, altitude: last.altitude,
                   horizontalAccuracy: last.horizontalAccuracy, verticalAccuracy: last.verticalAccuracy,
                   course: goodCourse ?? last.course, courseAccuracy: goodCourse == nil ? last.courseAccuracy : 10,
                   speed: standing ? 0 : now.speed, speedAccuracy: now.speedAccuracy,
                   timestamp: max(now.timestamp, last.timestamp.addingTimeInterval(0.001)))
    }
}
