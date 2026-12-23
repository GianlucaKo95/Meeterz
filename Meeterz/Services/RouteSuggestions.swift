import Foundation
import CoreLocation
import EventKit
import MapKit
import MapboxDirections
import MapboxNavigationCore
import Turf

/// Routenvorschlag wie bei Apple Karten: EIN Ziel, das jetzt wahrscheinlich ist – ein Kalendertermin mit Ort, zu dem man
/// bald losfahren muss, sonst ein Ort, den man um diese Zeit an diesem Wochentag oft ansteuert.
///
/// Die „wichtigen Orte“ von iOS sind für Apps nicht zugänglich. Meeterz lernt deshalb selbst: iOS meldet Aufenthalte
/// (CLVisit, stromsparend, auch im Hintergrund). Alles bleibt auf dem iPhone, nichts geht an den Server.
@MainActor
final class RouteSuggestions {
    static let shared = RouteSuggestions()

    struct Suggestion: Equatable {
        enum Reason: Equatable { case calendar(title: String, start: Date), frequent }
        let place: Place
        let reason: Reason
        /// Fahrzeit jetzt (s)
        let travelTime: TimeInterval
        /// Woher der Termin kommt (Kalendername), damit man sieht, warum er vorgeschlagen wird (14.12.)
        var calendarName: String? = nil

        /// Beim Termin „Termin 11:30 · Familienkalender“, beim häufigen Ziel nichts („Oft um diese Zeit“ war überflüssig, 14.12.)
        var reasonText: String? {
            guard case .calendar(_, let start) = reason else { return nil }
            let termin = String(localized: "Termin \(ActivityFormat.time(start))")
            return [termin, calendarName].compactMap { $0 }.joined(separator: " · ")
        }
        var arrival: Date { Date().addingTimeInterval(travelTime) }
        var isCalendar: Bool { if case .calendar = reason { true } else { false } }

        /// „Arbeit“ bzw. Termintitel
        var title: String {
            if case .calendar(let title, _) = reason { return title }
            return place.name
        }
        /// Wohin: beim Termin der Ort (Name bzw. Adresse), sonst die Adresse des häufigen Ziels
        var destinationText: String {
            if case .calendar = reason {
                let address = place.address?.replacingOccurrences(of: "\n", with: ", ")
                if place.name.isEmpty || place.name == title { return address ?? "" }
                if let address, !address.hasPrefix(place.name) { return place.name + " · " + address }
                return address ?? place.name
            }
            return place.address?.replacingOccurrences(of: "\n", with: ", ") ?? ""
        }
        /// „Termin 09:00 · 24 Min. · an 08:41“ bzw. „24 Min. · an 08:12“
        var detailText: String {
            let minutes = String(localized: "\(max(1, Int((travelTime / 60).rounded()))) Min.")
            return [reasonText, minutes, String(localized: "Ankunft \(ActivityFormat.time(arrival))")].compactMap { $0 }.joined(separator: " · ")
        }
        /// „24 Min. · Termin 09:00“ bzw. „24 Min. · Ankunft 08:12“
        var subtitle: String {
            let minutes = String(localized: "\(max(1, Int((travelTime / 60).rounded()))) Min.")
            if case .calendar(_, let start) = reason {
                return [minutes, String(localized: "Termin \(ActivityFormat.time(start))"), calendarName].compactMap { $0 }.joined(separator: " · ")
            }
            return minutes + " · " + String(localized: "Ankunft \(ActivityFormat.time(arrival))")
        }
    }

    /// Zuletzt ermittelter Vorschlag (für die Dashboard-Schnellwahl)
    private(set) var current: Suggestion?
    /// Route zum Vorschlag (für die Vorschau im Dashboard)
    private(set) var currentRoutes: NavigationRoutes?
    /// Abgelehnte Ziele: bis wann sie nicht erneut vorgeschlagen werden
    private var dismissed: [String: Date] = [:]
    private var computedAt = Date.distantPast
    /// Wann die gezeigte Vorschlagsroute berechnet wurde
    private var routesAt = Date.distantPast
    private var computing: Task<Suggestion?, Never>?
    /// Wächst die Route zum Vorschlag? (Ort, letzte Länge, wie oft in Folge länger geworden)
    private var growth: (place: String?, distance: CLLocationDistance?, count: Int) = (nil, nil, 0)

    // MARK: Einstellungen

    static let frequentKey = "suggest.frequent"
    static let calendarKey = "suggest.calendar"
    static var frequentEnabled: Bool {
        get { UserDefaults.standard.object(forKey: frequentKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: frequentKey) }
    }
    static var calendarEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: calendarKey) }
        set { UserDefaults.standard.set(newValue, forKey: calendarKey) }
    }

    /// Selbst gewählte Kalender für Vorschläge (Kennungen); nil = Standard: alle außer abonnierten und Geburtstagen
    static var chosenCalendars: Set<String>? {
        get { (UserDefaults.standard.array(forKey: "suggest.calendars") as? [String]).map(Set.init) }
        set { UserDefaults.standard.set(newValue.map(Array.init), forKey: "suggest.calendars") }
    }

    // MARK: Ermitteln

    /// Vorschlag für jetzt (höchstens alle 5 Minuten neu berechnet)
    func refresh(force: Bool = false) async -> Suggestion? {
        // Während einer Navigation kein Vorschlag nötig – sonst alle 5 Min. eine Routenanfrage (Diagnose 20.11.: „Zuhause –
        // 40 Min.“ mitten in der Fahrt zum Treffpunkt). Wie Android (dort während der Führung kein Vorschlag).
        if AppModel.shared.navigation.isNavigating { return current }
        // Nach einer Navigation in dieser Fahrt kein Vorschlag mehr, erst wieder nach Trennen und Neuverbinden (14.12.)
        if navigatedThisDrive { return nil }
        // Vorschlag nur beim Losfahren: Ist man schon > 500 m vom Startpunkt weg und es gab keinen, kommt auch keiner
        // mehr („Zuhause“ auf halber Strecke einer Besorgung, 21.12.). Ein schon gezeigter darf sich weiter aktualisieren.
        var underway = false
        if CarPlayController.shared.isConnected, let here = AppModel.shared.location.lastLocation,
           Date().timeIntervalSince(here.timestamp) < 60 {   // nur frische Standorte als Startpunkt
            let start = driveStart ?? here
            driveStart = start
            underway = here.distance(from: start) > 500
            if current == nil, underway { return nil }
        }
        let shownBefore = current
        if !force, Date().timeIntervalSince(computedAt) < 5 * 60 { return current }
        if let computing { return await computing.value }
        // Beim Einsteigen (force) immer die jetzt schnellste Route mit aktueller Verkehrslage, keine bis zu 5 Min. alte
        if force { routeCache.removeAll() }
        let task = Task { @MainActor in await self.compute() }
        computing = task
        var result = await task.value
        computing = nil
        computedAt = Date()
        // Unterwegs nie auf ein anderes Ziel wechseln: 22.12. wurde aus „Zuhause“ nach dem Losfahren „Finca Köhni“.
        // Passt das beim Start gezeigte Ziel nicht mehr, ist der Vorschlag weg.
        if underway, let new = result, new.place.id != shownBefore?.place.id {
            Diag.log("Routenvorschlag unterwegs nicht gewechselt (\(shownBefore?.title ?? "–") → \(new.title)) – zurückgezogen")
            result = nil
        }
        let entry = result.flatMap { routeCache[Self.key($0.place.coordinate)] }
        // Fährt man klar vom vorgeschlagenen Ort weg (Route dreimal in Folge je > 200 m länger), Vorschlag zurückziehen –
        // so wie „Nein“, für diese Fahrt (10.12.)
        if let result, let distance = entry?.routes.mainRoute.route.distance {
            if result.place.id == growth.place, let previous = growth.distance {
                if distance > previous + 200 { growth.count += 1 } else if distance < previous - 50 { growth.count = 0 }
            } else {
                growth = (result.place.id, nil, 0)
            }
            growth.distance = distance
            if growth.count >= 3 {
                dismissed[result.place.id] = Date().addingTimeInterval(3 * 3600)
                growth = (nil, nil, 0)
                Diag.log("Routenvorschlag zurückgezogen (man fährt weg, Route 3× länger geworden): \(result.title)")
                current = nil
                currentRoutes = nil
                CarPlayDashboard.suggestionChanged()
                CarPlayController.shared.suggestionUpdated()
                WidgetSnapshotWriter.shared.update(force: true)
                return nil
            }
        }
        // Auch bei gleichem Ziel: neu berechnete Route zeigen (vorher blieb die alte Linie stehen, wenn man anders fuhr)
        if result != current || (entry?.at ?? .distantPast) != routesAt {
            if result != current { Diag.log(result.map { "Routenvorschlag: \($0.title) – \($0.subtitle)" } ?? "Routenvorschlag: keiner") }
            current = result
            currentRoutes = entry?.routes
            routesAt = entry?.at ?? .distantPast
            CarPlayDashboard.suggestionChanged()
            CarPlayController.shared.suggestionUpdated()   // offene Vorschau nachziehen (vorher blieb sie beim Start stehen)
            WidgetSnapshotWriter.shared.update(force: true)
        }
        return result
    }

    /// Bei jeder Standortmeldung: Fährt man ohne Navigation, folgt die Vorschlagsroute – neu ab hier, sobald man mehr als
    /// 150 m neben ihr ist, sonst alle 2 Minuten (Startpunkt und Ankunftszeit bleiben aktuell)
    func follow(_ loc: CLLocation) {
        guard let current, let routes = currentRoutes, computing == nil, !AppModel.shared.navigation.isNavigating,
              loc.horizontalAccuracy < 50 else { return }
        // Ohne Navigation am vorgeschlagenen Ziel angekommen: Vorschlag (und offene Vorschau) beenden – vorher stand
        // zu Hause noch „Zuhause – 7 Min.“ mit der Route vom Losfahren (Foto 22.11.)
        if loc.coordinate.distance(to: current.place.coordinate) < 150 {
            dismissed[current.place.id] = Date().addingTimeInterval(3 * 3600)
            self.current = nil
            currentRoutes = nil
            Diag.log("Am Vorschlagsziel angekommen: \(current.title)")
            CarPlayDashboard.suggestionChanged()
            CarPlayController.shared.suggestionUpdated()
            WidgetSnapshotWriter.shared.update(force: true)
            return
        }
        guard loc.speed > 3 else { return }
        let age = Date().timeIntervalSince(routesAt)
        guard age > 15 else { return }
        let off = routes.mainRoute.route.shape
            .flatMap { LineString($0.coordinates).closestCoordinate(to: loc.coordinate) }
            .map { $0.coordinate.distance(to: loc.coordinate) } ?? 0
        guard off > 150 || age > 120 else { return }
        if off > 150 { Diag.log("Routenvorschlag \(current.title): \(Int(off)) m neben der Route – neu ab hier") }
        routeCache[Self.key(current.place.coordinate)] = nil
        Task { _ = await refresh(force: true) }
    }

    /// „Zurück“ in der Vorschau: Vorschlag weg (auch im Dashboard) und dasselbe Ziel für diese Fahrt nicht mehr
    /// vorschlagen (bis CarPlay getrennt wird, höchstens 3 Stunden)
    func dismissCurrent() {
        guard let current else { return }
        dismissed[current.place.id] = Date().addingTimeInterval(3 * 3600)
        self.current = nil
        currentRoutes = nil
        Diag.log("Routenvorschlag abgelehnt: \(current.title)")
        CarPlayDashboard.suggestionChanged()
    }

    /// Fahrt vorbei (CarPlay getrennt): abgelehnte Vorschläge dürfen bei der nächsten Fahrt wieder kommen
    func newDrive() { dismissed.removeAll(); navigatedThisDrive = false; driveStart = nil }
    /// Wo diese Fahrt begann (erster Standort mit verbundenem Auto)
    var driveStart: CLLocation?
    /// In dieser Fahrt wurde navigiert: danach keine Vorschläge mehr bis zur nächsten Fahrt
    var navigatedThisDrive = false

    /// Fahrt gestartet: Vorschlag ist erledigt
    func clearCurrent() {
        navigatedThisDrive = true
        guard current != nil else { return }
        current = nil
        currentRoutes = nil
        routesAt = .distantPast
        computedAt = Date()
        CarPlayDashboard.suggestionChanged()
    }

    private func isDismissed(_ place: Place) -> Bool {
        dismissed = dismissed.filter { $0.value > Date() }
        return dismissed[place.id] != nil
    }

    private func compute() async -> Suggestion? {
        guard let here = AppModel.shared.location.lastLocation else { return nil }
        if Self.calendarEnabled, let s = await calendarSuggestion(from: here) { return s }
        if Self.frequentEnabled, let s = await frequentSuggestion(from: here) { return s }
        return nil
    }

    // MARK: Kalender

    private let store = EKEventStore()
    private var geocoded: [String: CLLocationCoordinate2D] = [:]

    /// Kalenderzugriff anfragen (beim Einschalten in den Einstellungen)
    func requestCalendarAccess() async -> Bool {
        do { return try await store.requestFullAccessToEvents() } catch { return false }
    }

    var calendarAuthorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    /// Alle Kalender des Geräts (für die Auswahl in den Einstellungen), nach Konto und Name sortiert
    var allCalendars: [EKCalendar] {
        guard calendarAuthorized else { return [] }
        return store.calendars(for: .event).sorted { ($0.source.title, $0.title) < ($1.source.title, $1.title) }
    }

    /// Wird dieser Kalender für Vorschläge gelesen? (eigene Auswahl oder Standard)
    func isUsed(_ calendar: EKCalendar) -> Bool {
        Self.chosenCalendars.map { $0.contains(calendar.calendarIdentifier) }
            ?? (calendar.type != .subscription && calendar.type != .birthday)
    }

    func setUsed(_ calendar: EKCalendar, _ used: Bool) {
        var chosen = Self.chosenCalendars ?? Set(allCalendars.filter(isUsed).map(\.calendarIdentifier))
        if used { chosen.insert(calendar.calendarIdentifier) } else { chosen.remove(calendar.calendarIdentifier) }
        Self.chosenCalendars = chosen
        computedAt = .distantPast   // Vorschlag beim nächsten Mal neu berechnen
    }

    /// Termin mit Ort, zu dem man in spätestens 30 Minuten losfahren muss (Fahrzeit + 5 Min. Puffer)
    private func calendarSuggestion(from here: CLLocation) async -> Suggestion? {
        guard calendarAuthorized else { return nil }
        let now = Date()
        // Nur die gewählten Kalender (21.11.: „Lehrgang“ kam aus einem Kalender, den Luca nicht als seinen sieht)
        let calendars = store.calendars(for: .event).filter(isUsed)
        guard !calendars.isEmpty else { return nil }
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-10 * 60), end: now.addingTimeInterval(6 * 3600),
                                                 calendars: calendars)
        let events = store.events(matching: predicate)
            .filter { !$0.isAllDay && $0.startDate > now.addingTimeInterval(-10 * 60) }
            // Abgelehnte und nicht angenommene Einladungen sind nicht mein Termin
            .filter { event in
                let me = event.attendees?.first { $0.isCurrentUser }
                return me.map { $0.participantStatus != .declined && $0.participantStatus != .pending } ?? true
            }
            .sorted { $0.startDate < $1.startDate }
        for event in events.prefix(5) {
            guard let coordinate = await coordinate(of: event),
                  here.coordinate.distance(to: coordinate) > 300 else { continue }
            // Grob vorsortieren (Luftlinie mit 40 km/h), bevor eine Route angefragt wird
            let rough = here.coordinate.distance(to: coordinate) / (40 / 3.6)
            guard event.startDate.timeIntervalSince(now) - rough < 3 * 3600 else { continue }
            let name = event.structuredLocation?.title?.split(separator: "\n").first.map(String.init) ?? event.location ?? event.title ?? ""
            let place = Place(id: "event-\(event.eventIdentifier ?? UUID().uuidString)", name: name, address: event.location,
                              coordinate: coordinate)
            guard !isDismissed(place), let travel = await travelTime(to: coordinate, from: here) else { continue }
            let leave = event.startDate.addingTimeInterval(-travel - 5 * 60)
            guard leave.timeIntervalSince(now) <= 30 * 60 else { continue }   // noch zu früh
            // Käme man über 15 Min. zu spät an, ist der Termin gelaufen (17.11.: „Reformer Balance“ noch 19:06 vorgeschlagen)
            guard now.addingTimeInterval(travel) <= event.startDate.addingTimeInterval(15 * 60) else { continue }
            Diag.log("Termin-Vorschlag „\(event.title ?? name)“ aus Kalender „\(event.calendar.title)“ (\(event.calendar.source.title))")
            return Suggestion(place: place, reason: .calendar(title: event.title ?? name, start: event.startDate), travelTime: travel,
                              calendarName: event.calendar.title)
        }
        return nil
    }

    private func coordinate(of event: EKEvent) async -> CLLocationCoordinate2D? {
        if let geo = event.structuredLocation?.geoLocation { return geo.coordinate }
        guard let text = event.location?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if let cached = geocoded[text] { return cached }
        // Online-Termine haben oft nur einen Link als Ort
        if text.contains("http") || text.lowercased().contains("teams") || text.lowercased().contains("zoom") { return nil }
        guard let placemark = try? await CLGeocoder().geocodeAddressString(text).first,
              let coordinate = placemark.location?.coordinate else { return nil }
        geocoded[text] = coordinate
        return coordinate
    }

    // MARK: Häufige Orte

    private func frequentSuggestion(from here: CLLocation) async -> Suggestion? {
        guard let spot = FrequentPlaces.shared.likelyDestination(now: Date(), from: here.coordinate) else { return nil }
        // Favoriten erst nach dem Anmelden: Start im Hintergrund rechnete vorher ohne sie – aus „Zuhause“ wurde das
        // Geschäft gegenüber („Maler und Lackierer Björn Duwe“, 23.12.). Kurz warten, sonst kein Vorschlag.
        for _ in 0..<20 where !AppModel.shared.favorites.isLoaded { try? await Task.sleep(for: .milliseconds(500)) }
        guard AppModel.shared.favorites.isLoaded else {
            Diag.log("Routenvorschlag: Favoriten noch nicht geladen – kein Vorschlag aus häufigen Orten")
            return nil
        }
        var place = Self.favoritePlace(near: spot.coordinate) ?? spot.place
        if place.id == spot.place.id, let poi = await poi(near: spot) { place = poi }
        guard !isDismissed(place) else { return nil }
        guard let travel = await travelTime(to: place.coordinate, from: here) else { return nil }
        return Suggestion(place: place, reason: .frequent, travelTime: travel)
    }

    /// Gelernte Orte liegen dort, wo das iPhone den Tag verbringt – bei der Arbeit z. B. mitten im Gebäude am
    /// Schreibtisch. Ist das ein gespeicherter Favorit (Zuhause, Arbeit …), dessen Adresse ansteuern: Die Route zum
    /// Sitzplatz führte über eine andere Straße zur Rückseite des Gebäudes (24.11.).
    static func favoritePlace(near coordinate: CLLocationCoordinate2D) -> Place? {
        let favorites = AppModel.shared.favorites
        let all = [favorites.home, favorites.work].compactMap { $0 } + favorites.others
        guard let fav = all.min(by: { $0.coordinate.distance(to: coordinate) < $1.coordinate.distance(to: coordinate) }),
              fav.coordinate.distance(to: coordinate) < 300 else { return nil }
        return Place(id: "favorite-\(fav.id.uuidString)", name: fav.label, address: fav.address, coordinate: fav.coordinate)
    }

    /// Kein Favorit, aber ein Geschäft, Fitnessstudio … am gelernten Ort: dieses ansteuern (Name, Eingang/Adresse)
    /// statt des Aufenthaltsorts. Einmal je Ort nachgeschlagen; die ID bleibt die des Orts (Ablehnen gilt weiter).
    private var poiCache: [String: Place?] = [:]

    private func poi(near spot: FrequentPlaces.Spot) async -> Place? {
        if let cached = poiCache[spot.place.id] { return cached }
        let request = MKLocalPointsOfInterestRequest(center: spot.coordinate, radius: 80)
        let items = (try? await MKLocalSearch(request: request).start().mapItems) ?? []
        let here = CLLocation(latitude: spot.coordinate.latitude, longitude: spot.coordinate.longitude)
        let place = items.filter { $0.name != nil }
            .min { CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude).distance(from: here)
                 < CLLocation(latitude: $1.coordinate.latitude, longitude: $1.coordinate.longitude).distance(from: here) }
            .map { item -> Place in
                let address: String?
                if #available(iOS 26.0, *) { address = item.address?.fullAddress } else { address = item.placemark.title }
                return Place(id: spot.place.id, name: item.name ?? spot.place.name,
                             address: address?.replacingOccurrences(of: "\n", with: ", "), coordinate: item.coordinate)
            }
        poiCache[spot.place.id] = place
        return place
    }

    // MARK: Fahrzeit

    private var routeCache: [String: (time: TimeInterval, routes: NavigationRoutes, at: Date)] = [:]

    private static func key(_ c: CLLocationCoordinate2D) -> String { String(format: "%.4f,%.4f", c.latitude, c.longitude) }

    private func travelTime(to coordinate: CLLocationCoordinate2D, from here: CLLocation) async -> TimeInterval? {
        let key = Self.key(coordinate)
        if let c = routeCache[key], Date().timeIntervalSince(c.at) < 5 * 60 { return c.time }
        let options = NavigationRouteOptions(
            waypoints: [Waypoint(location: here, name: nil), Waypoint(coordinate: coordinate, name: nil)],
            profileIdentifier: .automobileAvoidingTraffic, locale: Locale.navigation, distanceUnit: .kilometer)
        RoutePreferences.apply(to: options)
        options.includesAlternativeRoutes = false   // ein Vorschlag, eine Route
        let provider = navigationProvider.mapboxNavigation.routingProvider()
        guard let routes = try? await provider.calculateRoutes(options: options).value else { return nil }
        let time = routes.mainRoute.route.expectedTravelTime
        routeCache[key] = (time, routes, Date())
        return time
    }
}

/// Selbst gelernte häufige Ziele: Aufenthalte (iOS-Besuche) werden zu Orten zusammengefasst, je Ort mit den Ankunftszeiten.
/// Vorhersage: Orte, an denen man an diesem Wochentag (bzw. Werktag/Wochenende) um diese Zeit oft ankommt.
@MainActor
final class FrequentPlaces {
    static let shared = FrequentPlaces()

    struct Spot: Codable, Identifiable, Sendable {
        var id = UUID()
        var lat: Double
        var lng: Double
        var name: String?
        var arrivals: [Date] = []
        var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lng) }
        var place: Place {
            Place(id: "frequent-\(id.uuidString)", name: name ?? String(localized: "Häufiger Ort"), address: nil, coordinate: coordinate)
        }
    }

    private(set) var spots: [Spot] = []
    private static let radius: CLLocationDistance = 150
    private static let maxSpots = 150
    private static let maxArrivals = 80

    private var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("frequent-places.json")
    }

    init() {
        if let data = try? Data(contentsOf: url), let list = try? JSONDecoder().decode([Spot].self, from: data) { spots = list }
    }

    /// Aufenthalt von iOS (nur die Ankunft zählt; Abfahrtsmeldungen derselben Ankunft werden zusammengeführt)
    func record(coordinate: CLLocationCoordinate2D, accuracy: CLLocationAccuracy, arrival: Date) {
        guard RouteSuggestions.frequentEnabled, accuracy >= 0, accuracy < 250,
              arrival > Date.distantPast.addingTimeInterval(1), arrival < Date().addingTimeInterval(60) else { return }
        let index: Int
        if let i = spots.firstIndex(where: { $0.coordinate.distance(to: coordinate) < Self.radius }) {
            index = i
            // Dieselbe Ankunft kommt mit der Abfahrt noch einmal
            if spots[i].arrivals.contains(where: { abs($0.timeIntervalSince(arrival)) < 10 * 60 }) { return }
            spots[i].arrivals.append(arrival)
            if spots[i].arrivals.count > Self.maxArrivals { spots[i].arrivals.removeFirst(spots[i].arrivals.count - Self.maxArrivals) }
        } else {
            spots.append(Spot(lat: coordinate.latitude, lng: coordinate.longitude, arrivals: [arrival]))
            index = spots.count - 1
            if spots.count > Self.maxSpots {
                // Am längsten nicht besuchte Orte zuerst vergessen
                spots.sort { ($0.arrivals.last ?? .distantPast) > ($1.arrivals.last ?? .distantPast) }
                spots.removeLast(spots.count - Self.maxSpots)
            }
        }
        Diag.log("Aufenthalt gemerkt: \(spots.firstIndex(where: { $0.coordinate.distance(to: coordinate) < Self.radius }).map { spots[$0].name ?? "Ort \($0 + 1)" } ?? "?") (\(ActivityFormat.time(arrival)))")
        if index < spots.count, spots[index].name == nil { Task { await self.name(spotAt: coordinate) } }
        save()
    }

    /// Wahrscheinlichstes Ziel jetzt: Ankünfte der letzten 8 Wochen im Fenster „jetzt bis in 90 Minuten“,
    /// gleicher Wochentag zählt voll, gleiche Art Tag (Werktag/Wochenende) halb – Letzteres nur bei Orten, die man zu
    /// dieser Zeit an mindestens 3 verschiedenen Wochentagen anfährt. Ein Ort, der nur montags dran ist, kommt dienstags
    /// nicht (15.12.). Mindestens 3 solche Ankünfte.
    func likelyDestination(now: Date, from here: CLLocationCoordinate2D) -> Spot? {
        Self.likely(in: spots, now: now, from: here)
    }

    nonisolated static func likely(in spots: [Spot], now: Date, from here: CLLocationCoordinate2D) -> Spot? {
        let calendar = Calendar.current
        let weekday = calendar.component(.weekday, from: now)
        let weekend = calendar.isDateInWeekend(now)
        let nowMinutes = Self.minutes(now)
        var best: (spot: Spot, score: Double, count: Int)?
        for spot in spots where spot.coordinate.distance(to: here) > 500 {
            let inWindow = spot.arrivals.filter { arrival in
                let age = now.timeIntervalSince(arrival)
                guard age > 0, age < 56 * 86400 else { return false }
                var delta = Self.minutes(arrival) - nowMinutes
                if delta < -12 * 60 { delta += 24 * 60 }
                return delta >= -15 && delta <= 90
            }
            let days = Set(inWindow.filter { calendar.isDateInWeekend($0) == weekend }.map { calendar.component(.weekday, from: $0) })
            var score = 0.0, count = 0
            for arrival in inWindow {
                let age = now.timeIntervalSince(arrival)
                let sameDay = calendar.component(.weekday, from: arrival) == weekday
                let sameKind = calendar.isDateInWeekend(arrival) == weekend && days.count >= 3
                guard sameDay || sameKind else { continue }
                score += (sameDay ? 1 : 0.5) * exp(-age / (30 * 86400))
                count += 1
            }
            if count >= 3, score >= 1.5, score > (best?.score ?? 0) { best = (spot, score, count) }
        }
        return best?.spot
    }

    func clear() {
        spots = []
        save()
        Diag.log("Gelernte Orte gelöscht")
    }

    // MARK: Intern

    nonisolated private static func minutes(_ date: Date) -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    /// Name: Favorit (Zuhause, Arbeit …) in der Nähe, sonst Ortsname oder Straße
    private func name(spotAt coordinate: CLLocationCoordinate2D) async {
        var name: String?
        let favorites = AppModel.shared.favorites
        let favs = [favorites.home, favorites.work].compactMap { $0 } + favorites.others
        if let fav = favs.first(where: { $0.coordinate.distance(to: coordinate) < Self.radius }) {
            name = fav.label
        } else if let p = try? await CLGeocoder().reverseGeocodeLocation(
            CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)).first {
            name = p.areasOfInterest?.first ?? [p.thoroughfare, p.subThoroughfare].compactMap { $0 }.joined(separator: " ")
            if name?.isEmpty ?? true { name = p.locality }
        }
        guard let name, let i = spots.firstIndex(where: { $0.coordinate.distance(to: coordinate) < Self.radius }) else { return }
        spots[i].name = name
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(spots) else { return }
        // Im Hintergrund bei gesperrtem iPhone lesbar (CarPlay startet die App oft gesperrt)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
