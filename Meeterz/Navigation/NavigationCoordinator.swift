import Foundation
import UIKit
import SwiftUI
import Combine
import CoreLocation
import Observation
import MapboxDirections
import MapboxNavigationCore
import MapboxNavigationUIKit

/// Ereignisse „route_end“ und „route_new“ im Standort-Kanal (Feldname nur gemeinsam mit Android ändern)
struct RouteEnd: Codable { let userId: UUID }

/// Ein Navigationskern für iPhone und CarPlay (Vorgabe von Mapbox).
@MainActor
let navigationProvider = MapboxNavigationProvider(coreConfig: meeterzCoreConfig(simulate: false))

/// Sprachansagen nur mit Apple-Stimmen (offline, ohne Mapbox Speech API).
/// Eigene Sprachausgabe: nimmt die in den Einstellungen gewählte oder beste installierte deutsche Stimme.
@MainActor
func meeterzCoreConfig(simulate: Bool, initialLocation: CLLocation? = nil) -> CoreConfig {
    CoreConfig(
        // Schnellere Route: mit CarPlay erst fragen (Hinweis „x Min. sparen – wechseln?“), sonst wie bisher automatisch
        routingConfig: RoutingConfig(fasterRouteDetectionConfig: FasterRouteDetectionConfig(
            fasterRouteApproval: .manually({ context in
                await CarPlayController.shared.approveFasterRoute(context.1)
            })
        )),
        // Live-Standort mit Sprungfilter: stehend an der Ampel kein Neuberechnen wegen GPS-Spiegelungen (21.11.)
        locationSource: simulate ? .simulation(initialLocation: initialLocation) : .custom(SteadyLocation.client),
        locale: Locale.navigation,
        ttsConfig: .custom(speechSynthesizer: MeeterzSpeechSynthesizer.shared)
    )
}

/// Routenplanung, Turn-by-Turn auf dem iPhone, Teilen der Route und Zwischenstopps.
@MainActor @Observable
final class NavigationCoordinator: NSObject {
    struct Preview: Identifiable {
        let id: UUID
        let destination: Place
        let routes: NavigationRoutes
        let mode: TravelMode
        init(id: UUID = UUID(), destination: Place, routes: NavigationRoutes, mode: TravelMode = .car) {
            self.id = id
            self.destination = destination
            self.routes = routes
            self.mode = mode
        }
        var eta: Date { Date().addingTimeInterval(routes.mainRoute.route.expectedTravelTime) }
        var distance: CLLocationDistance { routes.mainRoute.route.distance }
        /// Linien für die Vorschaukarte: zuerst die Hauptroute, danach Alternativen
        var lines: [[CLLocationCoordinate2D]] {
            options.compactMap { $0.shape?.coordinates }
        }
        /// Alle wählbaren Routen in fester Reihenfolge: Hauptroute, dann Alternativen
        var options: [Route] { [routes.mainRoute.route] + routes.alternativeRoutes.map(\.route) }
    }

    private(set) var isNavigating = false {
        didSet { if isNavigating != oldValue { TrafficLayer.routeActive = isNavigating } }
    }
    private(set) var isCalculating = false
    private(set) var destination: Place?
    private(set) var eta: Date?
    /// Ankunft vor dem Abkommen – zum Vergleich mit der neuen Route im Log
    @ObservationIgnored private var etaBeforeReroute: Date?
    /// Ankunft jetzt, aus dem aktuellen Fortschritt – `eta` wird nur beim Teilen (gedrosselt) neu berechnet und lag so bis
    /// zu einer Minute hinter der Ankunftszeit in CarPlay (03.12.: Karte 22:08, Zeitleiste 22:09)
    var liveEta: Date? {
        guard isNavigating, let p = core.navigation().currentRouteProgress?.routeProgress else { return eta }
        return Date().addingTimeInterval(p.durationRemaining + ChargingSession.shared.remainingChargeTime(p))
    }
    /// Restweg und -zeit der laufenden Navigation (für das CarPlay-Panel)
    private(set) var remaining: (distance: CLLocationDistance, duration: TimeInterval)?
    var preview: Preview?
    /// Gewählte Fortbewegungsart (wird gemerkt). Auf CarPlay gilt immer Auto.
    /// Startet immer mit Auto; in der Vorschau umstellbar. Wird nicht gespeichert – sonst blieb z. B. „Fahrrad“
    /// hängen, und die nächste lange Strecke scheiterte mit einem Fehler.
    var travelMode: TravelMode = .car
    /// Art der laufenden Navigation (für das Teilen der Route)
    @ObservationIgnored private(set) var activeMode: TravelMode = .car
    /// Selbst gewählte Zwischenstopps (Treffpunkt, Konvoi-Pause): bleiben, wenn ein neuer Ladeplan übernommen wird
    @ObservationIgnored private(set) var fixedStops: [Place] = []

    /// Mit CarPlay verbunden ist klar: man sitzt im Auto
    var effectiveMode: TravelMode { CarPlayController.shared.isConnected ? .car : travelMode }

    @ObservationIgnored private weak var phoneController: NavigationViewController?
    /// Während CarPlay führt: nur die Liste der Anweisungen auf dem iPhone (wie Apple Karten), keine zweite Karte
    @ObservationIgnored private weak var phoneSteps: UIViewController?
    @ObservationIgnored private var overlay: FriendOverlay?
    @ObservationIgnored private var recenterTask: Task<Void, Never>?
    @ObservationIgnored private var signTimer: Timer?
    @ObservationIgnored private var overviewToken: AnyCancellable?
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()

    private var core: MapboxNavigation { navigationProvider.mapboxNavigation }

    /// Nur im Debug-Build: Fahrt simulieren statt echtem GPS (für Tests am Schreibtisch)
    static var simulate: Bool {
        get {
            #if DEBUG
            UserDefaults.standard.bool(forKey: "dev.simulate")
            #else
            false
            #endif
        }
        set { UserDefaults.standard.set(newValue, forKey: "dev.simulate") }
    }

    // MARK: Route planen

    /// Berechnet Routen (mit Live-Traffic) vom aktuellen Standort über optionale Zwischenstopps zum Ziel.
    func calculate(to place: Place, via stops: [Place] = [], mode: TravelMode? = nil, silent: Bool = false) async -> NavigationRoutes? {
        let mode = mode ?? effectiveMode
        guard let origin = AppModel.shared.location.lastLocation?.coordinate else {
            AppModel.shared.show(String(localized: "Dein Standort ist noch nicht bekannt."))
            return nil
        }
        isCalculating = true
        defer { isCalculating = false }

        let target = await Entrances.access(for: place.coordinate, address: place.address) ?? place.coordinate
        let waypoints = [Waypoint(coordinate: origin)]
            + stops.map { Waypoint(coordinate: $0.coordinate, name: $0.name) }
            + [Waypoint(coordinate: target, name: place.name)]
        let options = NavigationRouteOptions(waypoints: waypoints, profileIdentifier: mode.profile,
                                             locale: Locale.navigation, distanceUnit: .kilometer)
        RoutePreferences.apply(to: options)

        do {
            let routes = try await core.routingProvider().calculateRoutes(options: options).value
            // Auto: bis zu drei Routen – schnellste, kürzeste, ohne Autobahn
            guard mode == .car, stops.isEmpty else { return routes }
            return await RouteVariety.widen(routes, options: options, using: core.routingProvider())
        } catch where !options.roadClassesToAvoid.isEmpty {
            // Ohne Maut/Autobahn/Fähre nicht erreichbar (z. B. Insel nur per Fähre): dann normal, mit Hinweis
            let plain = NavigationRouteOptions(waypoints: waypoints, profileIdentifier: mode.profile,
                                               locale: Locale.navigation, distanceUnit: .kilometer)
            if let routes = try? await core.routingProvider().calculateRoutes(options: plain).value {
                if !silent { AppModel.shared.show(String(localized: "Nicht möglich \(RoutePreferences.summary ?? "") – Route ohne Einschränkung"), isError: false) }
                return routes
            }
            if !silent { AppModel.shared.show(Self.friendly(error)) }
            return nil
        } catch {
            if !silent {
                AppModel.shared.show(mode == .car ? Self.friendly(error)
                    : String(localized: "Keine Route \(mode.activity) gefunden – für lange Strecken auf „Auto“ umstellen."))
            }
            return nil
        }
    }

    /// Auto-Route zu einem Ort ohne Berechnen-Anzeige; mit `departing` Verkehrsprognose für diese Abfahrtszeit
    func driveRoute(to coordinate: CLLocationCoordinate2D, departing: Date? = nil) async -> Route? {
        guard let origin = AppModel.shared.location.lastLocation?.coordinate else { return nil }
        let options = NavigationRouteOptions(waypoints: [Waypoint(coordinate: origin), Waypoint(coordinate: coordinate)],
                                             profileIdentifier: .automobileAvoidingTraffic,
                                             locale: Locale.navigation, distanceUnit: .kilometer)
        options.departAt = departing
        RoutePreferences.apply(to: options)
        return try? await core.routingProvider().calculateRoutes(options: options).value.mainRoute.route
    }

    /// Fahrzeit mit dem Auto zu einem Ort, ohne die Berechnen-Anzeige der App (z. B. für die Zielliste auf CarPlay)
    func driveTime(to coordinate: CLLocationCoordinate2D) async -> TimeInterval? {
        guard let origin = AppModel.shared.location.lastLocation?.coordinate else { return nil }
        let options = NavigationRouteOptions(waypoints: [Waypoint(coordinate: origin), Waypoint(coordinate: coordinate)],
                                             profileIdentifier: .automobileAvoidingTraffic,
                                             locale: Locale.navigation, distanceUnit: .kilometer)
        RoutePreferences.apply(to: options)
        let routes = try? await core.routingProvider().calculateRoutes(options: options).value
        return routes?.mainRoute.route.expectedTravelTime
    }

    func planRoute(to place: Place, mode requested: TravelMode? = nil) async {
        let mode = requested ?? .car
        travelMode = mode
        // Nur die jeweils letzte Planung zählt; läuft inzwischen eine Fahrt, keine Vorschau mehr darüber legen
        planGeneration &+= 1
        let generation = planGeneration
        guard let routes = await calculate(to: place, mode: mode) else { return }
        guard generation == planGeneration, !isNavigating else {
            Diag.log("Routenplanung auf dem iPhone verworfen (\(isNavigating ? "Navigation läuft" : "neueres Ziel"))")
            return
        }
        preview = Preview(destination: place, routes: routes, mode: mode)
    }
    @ObservationIgnored private var planGeneration = 0

    /// Vorschau mit anderer Fortbewegungsart neu berechnen (gleiche Vorschau-ID, das Fenster bleibt offen)
    func recalculate(_ old: Preview, mode: TravelMode) async -> Preview? {
        guard let routes = await calculate(to: old.destination, mode: mode) else { return nil }
        travelMode = mode
        return Preview(id: old.id, destination: old.destination, routes: routes, mode: mode)
    }

    /// Gibt es für diese Art überhaupt eine Route zum Ort? (Treffpunkt-Vorschlag)
    func canReach(_ place: Place, mode: TravelMode) async -> Bool {
        await calculate(to: place, mode: mode, silent: true) != nil
    }

    // MARK: Navigation starten / beenden

    func start(_ preview: Preview) {
        self.preview = nil
        activeMode = preview.mode
        destination = preview.destination
        AppModel.shared.recents.record(preview.destination)
        // Fußweg danach nur nach Parkplatz-Vorschlag (parkInstead) oder wenn die Route vor dem Ziel endet (30.12.)
        if preview.mode == .car { WalkOn.planned(to: preview.destination, routeEnd: preview.routes.mainRoute.route.shape?.coordinates.last) }
        else { WalkOn.forget() }
        remaining = (preview.distance, preview.routes.mainRoute.route.expectedTravelTime)

        navigationProvider.apply(coreConfig: meeterzCoreConfig(
            simulate: Self.simulate,
            initialLocation: AppModel.shared.location.lastLocation
        ))

        presentPhone(routes: preview.routes, fromCarPlay: false)
    }

    /// Turn-by-Turn auf dem iPhone anzeigen. Beim Start auf CarPlay mit den dort laufenden Routen –
    /// so sieht man die Fahrt auch auf dem Handy (wie bei Apple Karten).
    private func presentPhone(routes: NavigationRoutes, fromCarPlay: Bool) {
        if fromCarPlay, CarPlayController.shared.isConnected {
            presentStepsList()
            return
        }
        // Kein Mapbox-Neuberechnungston: Er stoppt die Sprachausgabe und schaltet die gemeinsame Audiositzung
        // 1 s später ab – genau dann läuft die erste Ansage der neuen Route und brach mittendrin ab (03.11.)
        navigationProvider.routeVoiceController.playsRerouteSound = false
        let options = NavigationOptions(
            mapboxNavigation: core,
            voiceController: navigationProvider.routeVoiceController,
            eventsManager: navigationProvider.eventsManager(),
            styles: NavigationStyles.phone(),
            predictiveCacheManager: navigationProvider.predictiveCacheManager
        )
        let controller = NavigationViewController(navigationRoutes: routes, navigationOptions: options)
        controller.modalPresentationStyle = .fullScreen
        controller.routeLineTracksTraversal = true
        controller.usesNightStyleInDarkMode = true
        controller.delegate = self
        phoneController = controller
        // Hell/Dunkel des iPhones sofort übernehmen, auch mitten in der Fahrt
        controller.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: NavigationViewController, _: UITraitCollection) in
            self?.applyMapStyle()
        }

        // Vorfahrt achten / Stopp unter dem Tempolimit auf dem iPhone (CarPlay: eigener Takt in CarPlayExtras)
        signTimer?.invalidate()
        signTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let view = self?.phoneController?.navigationView.speedLimitView else { return }
                RightOfWaySigns.shared.update(below: [view])
            }
        }

        if !fromCarPlay { beginTracking() }

        // Erst das Vorschau-Sheet schließen lassen, dann die Navigation darüber legen.
        // Das Schließen dauert unterschiedlich lang; ein Present auf ein noch schließendes Sheet
        // schlägt stillschweigend fehl – deshalb warten und notfalls erneut versuchen.
        Task { @MainActor [weak self] in
            for attempt in 0..<30 {
                try? await Task.sleep(for: .milliseconds(attempt == 0 ? 450 : 300))
                guard let top = UIApplication.topViewController(),
                      !top.isBeingDismissed, !top.isBeingPresented,
                      top !== controller else { continue }
                top.present(controller, animated: true) {
                    Self.installMuteButton(on: controller)
                    self?.installOverviewButton(on: controller)
                    Self.installDriveButtons(on: controller)
                    self?.startAutoRecenter(controller)
                    NavigationZoom.closer(controller.navigationMapView)
                    controller.navigationMapView?.showsAlternatives = false   // nur die eigene Route (wie CarPlay, 21.12.)
                    self?.phoneMap = controller.navigationMapView
                    if let mapView = controller.navigationMapView?.mapView {
                        Satellite3DBuildings.install(
                            on: mapView,
                            satellite: UserDefaults.standard.object(forKey: "map.satellite") as? Bool ?? true
                        )
                        TrafficLayer.install(on: mapView)
                        let o = FriendOverlay(mapView: mapView) { true }
                        o.start()
                        self?.overlay = o
                    }
                    if !fromCarPlay { CarPlayController.shared.beginNavigationIfConnected() }
                    // Prüfen statt raten: läuft die Führung wirklich (nicht Leerlauf/freie Fahrt)?
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(5))
                        Diag.log("Mapbox-Zustand 5 s nach dem Start der Route: \(navigationProvider.tripSession().currentSession.state)")
                    }
                }
                try? await Task.sleep(for: .milliseconds(600))
                if controller.presentingViewController != nil { return }
            }
            let top = UIApplication.topViewController()
            let info = top.map { "\(type(of: $0)), Sheet: \($0.presentationController is UISheetPresentationController), schließt: \($0.isBeingDismissed)" } ?? "kein Controller"
            if fromCarPlay {
                // CarPlay navigiert weiter – nur das iPhone zeigt die Fahrt nicht
                if self?.phoneController === controller { self?.phoneController = nil }
                Diag.log("iPhone-Navigation zur CarPlay-Fahrt nicht anzeigbar (\(info))")
                return
            }
            // Gar nicht anzeigbar: Zustand zurücksetzen, damit die Karte nicht „navigiert“
            self?.stop()
            AppModel.shared.show(String(localized: "Navigation konnte nicht gestartet werden (\(info))."))
        }
    }

    /// Wurde die Karte weggeschoben, springt die Kamera nach 10 s ohne Eingabe zurück zur Position.
    private func startAutoRecenter(_ controller: NavigationViewController) {
        recenterTask?.cancel()
        recenterTask = Task { @MainActor [weak controller] in
            var idleSeconds = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let camera = controller?.navigationMapView?.navigationCamera else { continue }
                if camera.currentCameraState == .idle {
                    idleSeconds += 1
                    if idleSeconds >= 10 {
                        camera.update(cameraState: .following)
                        idleSeconds = 0
                    }
                } else {
                    idleSeconds = 0
                }
            }
        }
    }

    /// Übersichts-Knopf, der in der Übersicht (oder nach Verschieben) zum Ortungspfeil wird – ein Tipp führt zurück
    /// zur Abbiegeführung. Mapbox blendete stattdessen unten links einen eigenen „Fortsetzen“-Knopf ein; der entfällt.
    private func installOverviewButton(on controller: NavigationViewController) {
        // Alles hier nur schwach festhalten: Hielt das Abo das Navigationsbild fest, wurde es erst beim Start der
        // NÄCHSTEN Route freigegeben – und Mapbox schaltet beim Freigeben auf Leerlauf, sofern gerade eine Route läuft.
        // Genau das hielt am 31.10. jede weitere Route an (Karte stand, kein Fortschritt, Route nur in der Übersicht).
        guard var buttons = controller.floatingButtons, !buttons.isEmpty,
              let camera = controller.navigationMapView?.navigationCamera else { return }
        let button = UIButton(type: .system)
        MeeterzNavigationLook.style(button)
        button.layer.cornerRadius = 25
        button.layer.shadowOpacity = 0.25
        button.layer.shadowRadius = 4
        button.layer.shadowOffset = CGSize(width: 0, height: 2)
        button.widthAnchor.constraint(equalToConstant: 50).isActive = true
        button.heightAnchor.constraint(equalToConstant: 50).isActive = true
        weak var weakController = controller
        weak var weakCamera = camera
        func refresh(_ state: NavigationCameraState) {
            let following = state == .following
            button.setImage(UIImage(systemName: following ? "point.topleft.down.to.point.bottomright.curvepath"
                                                          : "location.north.line.fill"), for: .normal)
            button.accessibilityLabel = following ? String(localized: "Routenübersicht") : String(localized: "Zurück zur Navigation")
            // Mapbox' eigenen „Fortsetzen“-Knopf unsichtbar halten (Mapbox schaltet nur isHidden um)
            Self.hideResumeButton(in: weakController?.view)
        }
        refresh(camera.currentCameraState)
        button.addAction(UIAction { _ in
            guard let camera = weakCamera else { return }
            camera.update(cameraState: camera.currentCameraState == .following ? .overview : .following)
        }, for: .touchUpInside)
        overviewToken = camera.cameraStates
            .receive(on: DispatchQueue.main)
            .sink { state in MainActor.assumeIsolated { refresh(state) } }
        buttons[0] = button
        controller.floatingButtons = buttons
    }

    private static func hideResumeButton(in view: UIView?) {
        guard let view else { return }
        for sub in view.subviews {
            if sub is ResumeButton { sub.alpha = 0; sub.isUserInteractionEnabled = false } else { hideResumeButton(in: sub) }
        }
    }

    /// Zusätzliche Knöpfe während der Fahrt: Stopp entlang der Route suchen, Gefahr melden
    private static func installDriveButtons(on controller: NavigationViewController) {
        guard var buttons = controller.floatingButtons else { return }
        func make(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> UIButton {
            let button = UIButton(type: .system)
            button.setImage(UIImage(systemName: symbol), for: .normal)
            MeeterzNavigationLook.style(button)
            button.layer.cornerRadius = 25
            button.layer.shadowOpacity = 0.25
            button.layer.shadowRadius = 4
            button.layer.shadowOffset = CGSize(width: 0, height: 2)
            button.accessibilityLabel = label
            button.widthAnchor.constraint(equalToConstant: 50).isActive = true
            button.heightAnchor.constraint(equalToConstant: 50).isActive = true
            button.addAction(UIAction { _ in action() }, for: .touchUpInside)
            return button
        }
        weak var host = controller
        func present<V: View>(_ view: V) {
            let sheet = UIHostingController(rootView: view.environment(AppModel.shared))
            sheet.sheetPresentationController?.detents = [.medium(), .large()]
            sheet.sheetPresentationController?.prefersGrabberVisible = true
            host?.present(sheet, animated: true)
        }
        buttons.append(make("magnifyingglass", String(localized: "Stopp entlang der Route")) { present(StopSearchSheet()) })
        buttons.append(make("exclamationmark.triangle.fill", String(localized: "Gefahr melden")) { present(HazardReportSheet()) })
        // Ausrichtung direkt umschalten wie in Apple Karten: Fahrtrichtung oben ↔ Norden oben
        weak var orientation: UIButton?
        func symbol() -> String { MapPreferences.northUp ? "location.fill" : "location.north.line.fill" }
        let orientButton = make(symbol(), String(localized: "Ausrichtung")) {
            MapPreferences.setNorthUp(!MapPreferences.northUp)
            orientation?.setImage(UIImage(systemName: symbol()), for: .normal)
            orientation?.accessibilityValue = MapPreferences.northUp ? String(localized: "Norden oben") : String(localized: "Fahrtrichtung oben")
        }
        orientation = orientButton
        orientButton.accessibilityValue = MapPreferences.northUp ? String(localized: "Norden oben") : String(localized: "Fahrtrichtung oben")
        buttons.append(orientButton)
        controller.floatingButtons = buttons
    }

    /// Eigener, gut sichtbarer Stumm-Knopf anstelle des kleinen Mapbox-Knopfs
    private static func installMuteButton(on controller: NavigationViewController) {
        guard var buttons = controller.floatingButtons, buttons.count >= 2 else { return }
        let button = UIButton(type: .system)
        func refresh() {
            let mode = MeeterzSpeechSynthesizer.shared.mode
            button.setImage(UIImage(systemName: mode.symbol), for: .normal)
            button.accessibilityValue = mode.title
        }
        refresh()
        MeeterzNavigationLook.style(button)
        button.layer.cornerRadius = 25
        button.layer.shadowOpacity = 0.25
        button.layer.shadowRadius = 4
        button.layer.shadowOffset = CGSize(width: 0, height: 2)
        button.accessibilityLabel = String(localized: "Sprachansagen")
        button.widthAnchor.constraint(equalToConstant: 50).isActive = true
        button.heightAnchor.constraint(equalToConstant: 50).isActive = true
        // Wie Apple Karten: Tippen öffnet links daneben kurz Alle Ansagen / Nur Warnungen / Aus zur Auswahl
        button.addAction(UIAction { [weak controller] _ in
            guard let host = controller?.view else { return }
            VoicePicker.toggle(next: button, in: host) { CarPlayController.shared.refreshVoiceButton() }
        }, for: .touchUpInside)
        // Auch nach einem Wechsel in CarPlay das passende Symbol
        let observer = NotificationCenter.default.addObserver(forName: MeeterzSpeechSynthesizer.modeChanged, object: nil,
                                                              queue: .main) { [weak button] _ in
            MainActor.assumeIsolated {
                let mode = MeeterzSpeechSynthesizer.shared.mode
                button?.setImage(UIImage(systemName: mode.symbol), for: .normal)
                button?.accessibilityValue = mode.title
            }
        }
        objc_setAssociatedObject(button, &voiceObserverKey, Unobserve(observer), .OBJC_ASSOCIATION_RETAIN)
        buttons[1] = button
        controller.floatingButtons = buttons
    }

    /// Navigation wurde auf CarPlay gestartet (ohne iPhone-Oberfläche)
    func didBeginOnCarPlay(destination place: Place?) {
        if let place { destination = place; AppModel.shared.recents.record(place) }
        WalkOn.forget()
        activeMode = .car
        beginTracking()
        if let place {
            Task { @MainActor [weak self] in
                for _ in 0..<20 {
                    if let end = self?.core.tripSession().currentNavigationRoutes?.mainRoute.route.shape?.coordinates.last {
                        WalkOn.planned(to: place, routeEnd: end); return
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
        // Auch auf dem iPhone die laufende Fahrt zeigen (offene Sheets wie die Vorschau vorher schließen)
        guard phoneController == nil, phoneSteps == nil else { return }
        preview = nil
        Task { @MainActor [weak self] in
            for _ in 0..<20 {
                guard let self, self.isNavigating, self.phoneController == nil, self.phoneSteps == nil else { return }
                if let routes = self.core.tripSession().currentNavigationRoutes {
                    self.presentPhone(routes: routes, fromCarPlay: true)
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// iPhone-App kommt in den Vordergrund, während CarPlay navigiert, die Fahrt auf dem iPhone aber nicht zu sehen ist.
    /// Fall: CarPlay hat Meeterz frisch gestartet (App war ganz geschlossen) – dann gab es beim Start der Route noch
    /// gar kein iPhone-Fenster, in dem die Navigation hätte erscheinen können. Jetzt nachholen.
    func showCarPlayDriveOnPhoneIfNeeded() {
        guard isNavigating, phoneController == nil, phoneSteps == nil, CarPlayController.shared.isConnected,
              let routes = core.tripSession().currentNavigationRoutes else { return }
        Diag.log("iPhone geöffnet während CarPlay-Fahrt – zeige Navigation auch hier")
        preview = nil
        presentPhone(routes: routes, fromCarPlay: true)
    }

    /// Zwischenstopp (z. B. Treffpunkt, Konvoi-Pause) in die laufende Navigation einfügen – an der passenden Stelle,
    /// vorhandene Zwischenstopps (auch Ladestopps) bleiben
    @discardableResult
    func addStop(_ stop: Place) async -> Bool {
        guard isNavigating, let destination else {
            await planRoute(to: stop)
            return false
        }
        let via = ordered(remainingStops().filter { $0.coordinate.distance(to: stop.coordinate) > 150 } + [stop])
        guard let routes = await calculate(to: destination, via: via, mode: activeMode) else { return false }
        fixedStops.append(stop)
        core.tripSession().startActiveGuidance(with: routes, startLegIndex: 0)
        Diag.log("Zwischenstopp \(stop.name) eingefügt (\(via.count) Stopps)")
        AppModel.shared.show(String(localized: "\(stop.name) als Zwischenstopp hinzugefügt."), isError: false)
        return true
    }

    /// Parkhaus statt Ziel ansteuern (ParkingOffer); das eigentliche Ziel bleibt für den Fußweg danach (WalkOn)
    func parkInstead(_ lot: ParkingOffer.Lot, destination original: Place) async {
        let place = Place(id: "parking-\(lot.coordinate.latitude),\(lot.coordinate.longitude)", name: lot.name,
                          address: nil, coordinate: lot.coordinate, symbol: "parkingsign")
        guard isNavigating, let routes = await calculate(to: place, via: remainingStops(), mode: .car, silent: true) else { return }
        CarPlayController.shared.pauseAlerts()
        core.tripSession().startActiveGuidance(with: routes, startLegIndex: 0)
        destination = place
        WalkOn.driving(to: original)
        Diag.log("Parken am Ziel: \(lot.name) statt \(original.name)")
    }

    /// Ladeplan übernehmen: Ladestopps neu, selbst gewählte Stopps bleiben (in Reihenfolge entlang der Route)
    func applyChargeStops(_ charge: [Place]) async -> NavigationRoutes? {
        guard let destination else { return nil }
        let keep = remainingStops().filter { s in fixedStops.contains { $0.coordinate.distance(to: s.coordinate) < 150 } }
        let add = charge.filter { c in !keep.contains { $0.coordinate.distance(to: c.coordinate) < 300 } }
        return await calculate(to: destination, via: ordered(keep + add), mode: .car)
    }

    /// Noch vor mir liegende Zwischenziele der laufenden Route (Namen der eigenen Stopps bleiben erhalten)
    func remainingStops() -> [Place] {
        guard let route = core.tripSession().currentNavigationRoutes?.mainRoute.route else { return [] }
        let legIndex = core.navigation().currentRouteProgress?.routeProgress.legIndex ?? 0
        return route.legs.enumerated().dropLast().filter { $0.offset >= legIndex }.compactMap { _, leg in
            guard let w = leg.destination else { return nil }
            if let own = fixedStops.first(where: { $0.coordinate.distance(to: w.coordinate) < 150 }) { return own }
            return Place(id: "stop-\(w.coordinate.latitude),\(w.coordinate.longitude)", name: w.name ?? "",
                         address: nil, coordinate: w.coordinate, symbol: "bolt.car.fill")
        }
    }

    /// Ort für einen Zwischenstopp: `ahead` = Strecke entlang der Route bis dorthin (nur während der Fahrt),
    /// `price` = Spritpreise (nur Tankstellen in Deutschland, wenn bekannt)
    struct Stopover {
        let place: Place
        let ahead: Double?
        var price: FuelPrices.Price?

        /// „nach 12 km“, unter 200 m „Direkt hier“ (statt „nach 0 m“)
        var aheadText: String? {
            ahead.map { $0 < 200 ? String(localized: "Direkt hier") : String(localized: "nach \(ActivityFormat.distance($0))") }
        }
    }

    /// Wie weit voraus gesucht wird, wenn nichts anderes verlangt ist: Treffer in 400 km nützen beim Tanken nichts
    static let stopoverHorizon: Double = 80_000

    /// Orte einer Kategorie für unterwegs (iPhone und CarPlay): während der Fahrt entlang der restlichen Route
    /// (Mapbox „Search along route“, höchstens 5 Min. Umweg), in Reihenfolge auf der Strecke; sonst in der Nähe.
    /// `limitMeters`: nur bis zu diesem Punkt der Route (z. B. so weit der Akku reicht)
    func stopovers(_ kind: SearchService.Stopover, near me: CLLocationCoordinate2D, limitMeters: Double? = nil) async throws -> [Stopover] {
        let found = try await stopovers(kind, near: me, limit: limitMeters ?? Self.stopoverHorizon)
        // Auf den nächsten 80 km nichts: dann die ganze restliche Strecke
        if found.isEmpty, limitMeters == nil, isNavigating { return try await stopovers(kind, near: me, limit: nil) }
        return found
    }

    private func stopovers(_ kind: SearchService.Stopover, near me: CLLocationCoordinate2D, limit limitMeters: Double?) async throws -> [Stopover] {
        var ahead = isNavigating ? routeAhead(from: me) : nil
        // Strecke entlang der Route je Routenpunkt
        var along: [Double] = [0]
        if let route = ahead {
            for (a, b) in zip(route, route.dropFirst()) { along.append(along.last! + a.distance(to: b)) }
            if let limitMeters, let cut = along.firstIndex(where: { $0 > limitMeters }), cut > 1 {
                ahead = Array(route[..<cut])
                along = Array(along[..<cut])
            }
        }
        let places = try await SearchService.stopovers(kind, near: me, route: ahead)
        var result: [Stopover]
        if let ahead {
            // nur, was noch vor mir liegt – nach Reihenfolge auf der Strecke
            result = places.compactMap { place -> (Stopover, Int)? in
                guard let i = Self.nearestIndex(of: place.coordinate, in: ahead),
                      ahead[i].distance(to: place.coordinate) < 3_000 else { return nil }
                return (Stopover(place: place, ahead: along[i]), i)
            }.sorted { $0.1 < $1.1 }.map(\.0)
        } else {
            result = places.sorted { $0.coordinate.distance(to: me) < $1.coordinate.distance(to: me) }
                .map { Stopover(place: $0, ahead: nil) }
        }
        if kind == .gas {
            let prices = await FuelPrices.prices(for: result.prefix(10).map(\.place.coordinate))
            for (i, p) in prices.enumerated() { result[i].price = p }
            // Mapbox führt auch Mineralöl-Händler und Lager als Tankstelle („Gephy Vertriebs- und Lagergesellschaft“,
            // 26.11.). Öffentliche Tankstellen melden Preise – ohne Preis und mit Firmennamen fliegt der Treffer raus.
            result.removeAll { $0.price == nil && SearchService.looksLikeCompany($0.place.name) }
        }
        return result
    }

    /// Restliche Strecke ab der aktuellen Position, auf höchstens 300 Punkte ausgedünnt
    private func routeAhead(from me: CLLocationCoordinate2D) -> [CLLocationCoordinate2D]? {
        guard let coords = core.tripSession().currentNavigationRoutes?.mainRoute.route.shape?.coordinates,
              coords.count > 1,
              let start = Self.nearestIndex(of: me, in: coords)
        else { return nil }
        let rest = Array(coords[start...])
        guard rest.count > 1 else { return nil }
        let step = max(1, rest.count / 300)
        var thinned = stride(from: 0, to: rest.count, by: step).map { rest[$0] }
        if let last = rest.last, thinned.last.map({ $0.distance(to: last) > 1 }) ?? true { thinned.append(last) }
        return thinned
    }

    private static func nearestIndex(of point: CLLocationCoordinate2D, in coords: [CLLocationCoordinate2D]) -> Int? {
        coords.indices.min { coords[$0].distance(to: point) < coords[$1].distance(to: point) }
    }

    /// Ist dieser Halt ein selbst gewählter Stopp (nicht vom Ladeplan)?
    func isFixedStop(_ c: CLLocationCoordinate2D) -> Bool { fixedStops.contains { $0.coordinate.distance(to: c) < 150 } }

    /// Stopps nach ihrer Lage entlang der aktuellen Route sortieren
    private func ordered(_ stops: [Place]) -> [Place] {
        guard let shape = core.tripSession().currentNavigationRoutes?.mainRoute.route.shape?.coordinates, shape.count > 1 else { return stops }
        var cumulative = [0.0]
        for (a, b) in zip(shape, shape.dropFirst()) { cumulative.append(cumulative.last! + a.distance(to: b)) }
        func along(_ c: CLLocationCoordinate2D) -> Double {
            var best = (i: 0, d: Double.greatestFiniteMagnitude)
            for (i, p) in shape.enumerated() { let d = p.distance(to: c); if d < best.d { best = (i, d) } }
            return cumulative[best.i]
        }
        return stops.map { ($0, along($0.coordinate)) }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    /// Kartenart während der iPhone-Navigation sofort übernehmen (vorher galt sie erst bei der nächsten Route)
    /// Ausrichtung (Norden / Fahrtrichtung oben) in der laufenden iPhone-Navigation sofort übernehmen
    func applyOrientation() {
        guard let map = phoneMap, let source = map.navigationCamera.viewportDataSource as? MobileViewportDataSource else { return }
        NavigationZoom.orient(source, map: map)
    }

    func applyMapStyle() {
        guard let controller = phoneController else { return }
        controller.styleManager.styles = NavigationStyles.phone(dark: controller.traitCollection.userInterfaceStyle == .dark)
        if let mapView = controller.navigationMapView?.mapView {
            Satellite3DBuildings.install(on: mapView, satellite: UserDefaults.standard.object(forKey: "map.satellite") as? Bool ?? true)
            TrafficLayer.install(on: mapView)
        }
        Diag.log("iPhone-Navigation: Kartenstil gewechselt (Satellit=\(UserDefaults.standard.bool(forKey: "map.satellite")))")
    }

    /// Ohne Route, ohne CarPlay und im Hintergrund braucht niemand Mapbox' Ortung – anhalten spart Akku
    func idleIfUnused() {
        guard !isNavigating, !CarPlayController.shared.isConnected,
              UIApplication.shared.applicationState == .background else { return }
        navigationProvider.tripSession().setToIdle()
    }

    /// iPhone während einer CarPlay-Fahrt: Anweisungen als Liste
    private func presentStepsList() {
        guard phoneSteps == nil else { return }
        let name = destination?.name ?? String(localized: "Ziel")
        let host = UIHostingController(rootView: DriveStepsView(destinationName: name) {
            Task { @MainActor in
                Diag.log("Route auf dem iPhone beendet (Anweisungsliste)")
                CarPlayController.shared.endNavigationIfNeeded()
                AppModel.shared.navigation.stop()
            }
        }.environment(AppModel.shared))
        host.modalPresentationStyle = .fullScreen
        phoneSteps = host
        Task { @MainActor [weak self] in
            for attempt in 0..<30 {
                try? await Task.sleep(for: .milliseconds(attempt == 0 ? 450 : 300))
                guard self?.phoneSteps === host, self?.isNavigating == true else { return }
                guard let top = UIApplication.topViewController(), !top.isBeingDismissed, !top.isBeingPresented,
                      top !== host else { continue }
                top.present(host, animated: true)
                Diag.log("iPhone zeigt die Anweisungen der CarPlay-Fahrt als Liste")
                return
            }
        }
    }

    /// CarPlay getrennt, Fahrt läuft weiter: statt der Liste wieder die Navigationskarte auf dem iPhone
    func carPlayDisconnectedDuringDrive() {
        guard isNavigating, let list = phoneSteps else { return }
        phoneSteps = nil
        list.dismiss(animated: false)
        if let routes = core.tripSession().currentNavigationRoutes { presentPhone(routes: routes, fromCarPlay: true) }
    }

    func stop() {
        phoneSteps?.dismiss(animated: true)
        phoneSteps = nil
        guard isNavigating || phoneController != nil else { return }
        ConvoyFeed.shared.navigationEnded()
        subscriptions.removeAll()
        overlay?.stop()
        overlay = nil
        recenterTask?.cancel()
        recenterTask = nil
        signTimer?.invalidate()
        signTimer = nil
        RightOfWaySigns.shared.hideAll()
        // Ursache für „Karte bleibt nach dem Beenden komplett stehen“ (CarPlay, 27.10.): setToIdle schaltet Mapbox' Ortung
        // ganz ab. Die CarPlay-Karte bekommt ihren Standort aber genau daher – Pfeil und Kamera froren ein, bis die
        // nächste Route startete. Mit CarPlay darum in die freie Fahrt wechseln (Karte folgt weiter), sonst wie bisher
        // ganz anhalten (spart auf dem iPhone Akku).
        // Gilt genauso auf dem iPhone (z. B. zu Fuß), solange die App im Vordergrund ist; erst im Hintergrund ohne
        // CarPlay wird angehalten (siehe idleIfUnused).
        //
        // Reihenfolge wichtig (Karte stand am 28.10. zweimal trotzdem): Mapbox' NavigationViewController schaltet beim
        // Schließen und noch einmal beim Freigeben selbst auf Leerlauf, sofern noch „aktive Führung“ gilt. Beide Wechsel
        // (Leerlauf wie freie Fahrt) melden ihren Zustand erst verzögert, nachdem die Route entfernt ist – je nach
        // Reihenfolge gewann der Leerlauf und schaltete die Ortung ab. Darum: erst in die freie Fahrt wechseln, warten,
        // bis Mapbox sie meldet, und erst dann das iPhone-Navigationsbild schließen. Dann sieht es keine aktive Führung
        // mehr und lässt die Ortung in Ruhe.
        let controller = phoneController
        phoneController = nil
        overviewToken = nil   // hielt sonst das Navigationsbild fest (siehe installOverviewButton)
        if CarPlayController.shared.isConnected || UIApplication.shared.applicationState != .background {
            navigationProvider.tripSession().startFreeDrive()
            Diag.log("Navigation beendet – Mapbox in freier Fahrt (\(CarPlayController.shared.isConnected ? "CarPlay verbunden" : "App im Vordergrund"))")
            Task { @MainActor in
                let started = Date()
                while Date().timeIntervalSince(started) < 5 {
                    if case .freeDrive = navigationProvider.tripSession().currentSession.state { break }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                Diag.log("Freie Fahrt gemeldet nach \(String(format: "%.2f", Date().timeIntervalSince(started))) s – iPhone-Navigationsbild wird geschlossen")
                controller?.dismiss(animated: true)
                // Prüfen statt raten: Das Navigationsbild muss nach dem Schließen freigegeben sein. Bleibt es hängen,
                // schaltet Mapbox beim späteren Freigeben auf Leerlauf – mitten in die nächste Route.
                weak var released = controller
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(8))
                    Diag.log("iPhone-Navigationsbild nach dem Beenden freigegeben: \(released == nil ? "ja" : "NEIN – hält noch jemand fest")")
                }
                // Am Ziel schließt sich Mapbox' Navigationsbild selbst, bevor wir gefragt werden – sein Leerlauf wird dann
                // erst nach unserer freien Fahrt fertig gemeldet und überschreibt sie. Das ist kein Zufall, sondern
                // Mapbox' feste Reihenfolge; darum kurz nachsehen und die freie Fahrt in dem Fall noch einmal setzen.
                for _ in 0..<30 {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !self.isNavigating else { return }
                    if navigationProvider.tripSession().currentSession.state == .idle {
                        Diag.log("Mapbox meldete nach dem Beenden noch Leerlauf (Navigationsbild) – freie Fahrt erneut gesetzt")
                        navigationProvider.tripSession().startFreeDrive()
                        return
                    }
                }
            }
        } else {
            controller?.dismiss(animated: true)
            navigationProvider.tripSession().setToIdle()
        }
        // Prüfen statt raten: in welchem Zustand ist Mapbox kurz danach (soll freie Fahrt sein, nicht Leerlauf)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            Diag.log("Mapbox-Zustand 6 s nach dem Beenden: \(navigationProvider.tripSession().currentSession.state)")
        }
        isNavigating = false
        fixedStops = []
        ChargeMonitor.shared.stop()
        NavigationLiveActivityController.shared.end()
        AppModel.shared.location.setNavigating(false)
        destination = nil
        eta = nil
        remaining = nil
        announcedArrival = [:]
        Task {
            await AppModel.shared.routes.clearMine()
            // Freunde laden die Routen sofort neu, statt bis zu 30 s die alte Route zu zeigen
            if let me = AppModel.shared.profile?.id { await AppModel.shared.hub.broadcast(event: "route_end", RouteEnd(userId: me)) }
        }
    }

    // MARK: Ankunft

    /// Angekommen, auch wenn Mapbox es nicht merkt: Wer am Ziel vorbeifährt, um einen Parkplatz zu suchen, kam nie ans
    /// Ende der Route – Mapbox berechnete neu und führte zurück, obwohl man längst da war (02.12.). Darum selbst am echten
    /// Abstand zum Ziel messen: unter 30 m angekommen (am 02.12. bei 26 m vor dem letzten Abbiegen – so gewollt, man ist
    /// zu Hause und parkt); oder bis auf 100 m heran und danach wieder 40 m weiter weg (vorbeigefahren). Nur auf der
    /// letzten Etappe (Ladestopps zählen nicht) und erst nach 300 m Fahrt – sonst endete eine Fahrt, die nahe am Ziel
    /// beginnt, sofort.
    private func watchArrival() {
        var driven = false
        var closest = Double.infinity
        core.navigation().locationMatching
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, self.isNavigating, let dest = self.destination?.coordinate,
                          let progress = self.core.navigation().currentRouteProgress?.routeProgress,
                          progress.legIndex == progress.route.legs.count - 1 else { return }
                    if progress.distanceTraveled > 300 { driven = true }   // bleibt nach einer Neuberechnung (zählt neu)
                    guard driven else { return }
                    let d = state.location.distance(from: CLLocation(latitude: dest.latitude, longitude: dest.longitude))
                    if progress.distanceRemaining < 250 || d < 100 { closest = min(closest, d) }
                    if d <= 30 {
                        self.arrived("am Ziel, \(Int(d)) m", speak: false)   // Mapbox hat die Ankunft schon angesagt
                    } else if closest <= 50, d >= closest + 40 {
                        // Am Ziel vorbei (z. B. Parkplatz suchen). Nur wenn man wirklich dran vorbeikam (≤ 50 m) – vorher
                        // 100 m: Wer die Einfahrt in die Seitenstraße verpasste (Ziel 87 m entfernt), galt als angekommen (14.12.)
                        self.arrived("vorbeigefahren, nächster Abstand \(Int(closest)) m", speak: true)
                    } else if let pending = self.nearArrival {
                        // Kurz vor dem Ziel abgebogen: angekommen erst, wenn man dort auch anhält. Fährt man weiter weg,
                        // war es eine verpasste Abbiegung – Mapbox führt einfach zurück (14.12.)
                        if d > max(300, pending.distance + 150) || Date().timeIntervalSince(pending.since) > 180 {
                            Diag.log("Doch nicht angekommen (\(Int(d)) m vom Ziel, fährt weiter) – Navigation läuft weiter")
                            self.nearArrival = nil
                        } else if state.location.speed >= 0, state.location.speed < 1.5, d <= pending.distance + 50 {
                            // 15 s stehen, nicht weiter weg als beim Abweichen: geparkt – nicht nur an der Ampel nach
                            // einer verpassten Abbiegung (die führt meist erst ein Stück weg)
                            if let stopped = pending.stoppedSince {
                                if Date().timeIntervalSince(stopped) >= 15 {
                                    self.nearArrival = nil
                                    self.arrived("kurz vor dem Ziel abgebogen und angehalten, \(Int(d)) m entfernt", speak: true)
                                }
                            } else {
                                self.nearArrival?.stoppedSince = Date()
                            }
                        } else {
                            self.nearArrival?.stoppedSince = nil
                        }
                    }
                }
            }
            .store(in: &subscriptions)
    }

    /// Kurz vor dem Ziel abgebogen (03.12.: an der Arbeit in die Einfahrt zum Parkplatz, 200 m vor dem Routenende) –
    /// Mapbox berechnete zweimal neu und wollte zurückführen. Wer auf der letzten Etappe unter 300 m vor dem Ende von
    /// der Route abweicht und höchstens 300 m vom Ziel entfernt ist, ist angekommen.
    private func arrivedIfNearDestination() {
        guard isNavigating, let dest = destination?.coordinate, let here = AppModel.shared.location.lastLocation,
              let progress = core.navigation().currentRouteProgress?.routeProgress,
              progress.legIndex == progress.route.legs.count - 1, progress.distanceRemaining < 300 else { return }
        let d = here.distance(from: CLLocation(latitude: dest.latitude, longitude: dest.longitude))
        guard d < 300, nearArrival == nil else { return }
        // Nicht sofort beenden: Ob man in die Einfahrt abgebogen ist (03.12.) oder die Abbiegung verpasst hat (14.12.,
        // geradeaus weiter statt links hoch), zeigt erst, ob man anhält – siehe watchArrival
        Diag.log("Kurz vor dem Ziel von der Route abgewichen (\(Int(d)) m) – angekommen, sobald angehalten wird")
        nearArrival = (Date(), d, nil)
    }

    /// Kurz vor dem Ziel abgewichen: wann, wie weit vom Ziel, seit wann man steht
    @ObservationIgnored private var nearArrival: (since: Date, distance: CLLocationDistance, stoppedSince: Date?)?

    private func arrived(_ why: String, speak: Bool) {
        guard isNavigating else { return }
        nearArrival = nil
        Diag.log("Ziel erreicht (\(why)) – Navigation beendet")
        MeeterzSpeechSynthesizer.shared.arrivedAt = Date()
        if speak { MeeterzSpeechSynthesizer.shared.announce(String(localized: "Du bist angekommen")) }
        if CarPlayController.shared.isConnected, CarPlayController.shared.manager.carPlayNavigationViewController != nil {
            CarPlayController.shared.endNavigationAtDestination()   // beendet über Mapbox, ruft dann stop()
        } else {
            stop()
        }
    }

    // MARK: Route teilen

    private func beginTracking() {
        isNavigating = true
        // Kacheln entlang der Route aufs Gerät (ohne Netz weiter navigieren)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.isNavigating, self.activeMode == .car else { return }
            OfflineMaps.shared.route(self.core.tripSession().currentNavigationRoutes?.mainRoute.route.shape)
        }
        nearArrival = nil
        RouteSuggestions.shared.clearCurrent()   // Fahrt läuft: Vorschlag (und seine Vorschau im Dashboard) ist erledigt
        ChargeMonitor.shared.start()
        announceDeparture()
        AppModel.shared.location.setNavigating(true)
        subscriptions.removeAll()
        // Kein Mapbox-Neuberechnungston – auch bei Fahrten über CarPlay (dort war er noch an): Er stoppt die laufende
        // Ansage und schaltet die Audiositzung ab, die erste Ansage der neuen Route fiel weg (30.11./01.12.)
        navigationProvider.routeVoiceController.playsRerouteSound = false

        // Warum wurde neu berechnet? Mapbox wechselt auch ohne Abweichung auf eine schnellere Route – das klang wie
        // eine Neuberechnung, obwohl man auf der Route war (01.12.)
        core.navigation().rerouting
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard status.event is ReroutingStatus.Events.FetchingRoute else { return }
                MainActor.assumeIsolated {
                    self?.etaBeforeReroute = self?.eta
                    Diag.log("Neuberechnung: von der Route abgekommen")
                    MeeterzSpeechSynthesizer.shared.rerouted = true
                    self?.arrivedIfNearDestination()
                }
            }
            .store(in: &subscriptions)
        watchArrival()
        core.navigation().fasterRoutes
            .sink { status in
                if status.event is FasterRoutesStatus.Events.Applied { Diag.log("Neuberechnung: schnellere Route übernommen") }
            }
            .store(in: &subscriptions)

        // Fortschritt: höchstens jede Minute teilen (Verkehr ändert die Ankunftszeiten)
        core.navigation().routeProgress
            .compactMap { $0?.routeProgress }
            .throttle(for: .seconds(60), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] progress in
                Task { @MainActor in await self?.share(progress) }
            }
            .store(in: &subscriptions)

        // Neue Route (Umleitung, Zwischenstopp): sofort teilen – mit dem ersten Fortschritt der neuen Route. Vorher
        // wurde direkt beim Routenwechsel geteilt, da war der Fortschritt noch der alten Route: Freunde sahen bis zu
        // einer Minute die alte Strecke (21.12.). Danach Freunde live anstoßen, statt bis zu 30 s auf ihren Abgleich zu warten.
        core.navigation().routeProgress
            .compactMap { $0?.routeProgress }
            .removeDuplicates { $0.navigationRoutes.mainRoute.routeId == $1.navigationRoutes.mainRoute.routeId }
            .dropFirst()
            .sink { [weak self] progress in
                Task { @MainActor in
                    // Wie viel brachte die neue Route? (27.12.: nach dem Abkommen 5 Min. früher da – war die erste falsch?)
                    if let before = self?.etaBeforeReroute {
                        let after = Date().addingTimeInterval(progress.durationRemaining)
                        let minutes = Int((after.timeIntervalSince(before) / 60).rounded())
                        Diag.log("Neue Route: Ankunft \(ActivityFormat.time(after)) statt \(ActivityFormat.time(before)) (\(minutes >= 0 ? "+" : "")\(minutes) Min.), \(String(format: "%.1f", progress.distanceRemaining / 1000)) km")
                        self?.etaBeforeReroute = nil
                    }
                    await self?.share(progress)
                    if let me = AppModel.shared.profile?.id {
                        await AppModel.shared.hub.broadcast(event: "route_new", RouteEnd(userId: me))
                    }
                }
            }
            .store(in: &subscriptions)

        // Live-Aktivität (Sperrbildschirm, Dynamic Island): Abbiegung und Ankunft alle paar Sekunden
        NavigationLiveActivityController.shared.start(destinationName: destination?.name,
                                                      destination: destination?.coordinate)
        core.navigation().routeProgress
            .compactMap { $0?.routeProgress }
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { progress in
                Task { @MainActor in NavigationLiveActivityController.shared.update(progress) }
            }
            .store(in: &subscriptions)

        // Vor Abbiegungen flacher statt 2D (iPhone; CarPlay über ManeuverGuidance)
        core.navigation().routeProgress
            .compactMap { $0?.routeProgress }
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] progress in
                MainActor.assumeIsolated { NavigationZoom.applyManeuverPitch(self?.phoneMap, progress: progress) }
            }
            .store(in: &subscriptions)

        // Unfälle, Sperrungen, schwere Staus voraus (einmal je Ereignis)
        IncidentWatcher.shared.reset()
        friendNotice = nil
        HazardStore.shared.reset()
        ParkingOffer.shared.reset()
        core.navigation().routeProgress
            .compactMap { $0?.routeProgress }
            .throttle(for: .seconds(5), scheduler: RunLoop.main, latest: true)
            .sink { progress in
                Task { @MainActor in
                    IncidentWatcher.shared.check(progress)
                    HazardStore.shared.check(progress)   // von Fahrern gemeldete Gefahren
                    ParkingOffer.shared.check(progress)  // kurz vor dem Ziel: Parkhaus anbieten
                }
            }
            .store(in: &subscriptions)

        Task { await applyArrivalSharing() }
    }

    private func share(_ progress: RouteProgress) async {
        let points = RouteSampler.sharePoints(
            route: progress.route,
            distanceTraveled: progress.distanceTraveled,
            durationRemaining: progress.durationRemaining
        )
        // Ankunft inkl. noch anstehender Ladezeit (E-Auto mit Ladestopps)
        let arrival = Date().addingTimeInterval(progress.durationRemaining + ChargingSession.shared.remainingChargeTime(progress))
        eta = arrival
        checkDelay(eta: arrival)
        notifyFriend(eta: arrival, remaining: progress.durationRemaining)
        remaining = (progress.distanceRemaining, progress.durationRemaining)
        let dest = destination?.coordinate
            ?? progress.route.shape?.coordinates.last
            ?? AppModel.shared.location.lastLocation?.coordinate
        guard let dest else { return }
        // Inkognito oder „Routen verbergen“: Route gar nicht erst hochladen
        if let me = AppModel.shared.profile, me.isIncognito || me.routesHidden { return }
        await AppModel.shared.routes.shareMine(
            destinationName: destination?.name,
            destination: dest,
            eta: arrival,
            points: points,
            mode: activeMode
        )
    }

    // MARK: Verspätung automatisch melden

    /// Zuletzt mitgeteilte Ankunft je Treffen (am Anfang die erste berechnete)
    @ObservationIgnored private var announcedArrival: [UUID: Date] = [:]

    /// Karte der iPhone-Navigation (für die Neigung vor Abbiegungen)
    @ObservationIgnored private weak var phoneMap: NavigationMapView?

    /// Treffen, deren Partner schon „ist losgefahren“ bekommen haben (je Treffen einmal – auch über einen Neustart
    /// der App hinweg; sonst kam der Push beim Partner nach Neustart oder erneutem Losfahren ein zweites Mal, 08.12.)
    private var departedSent: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "push.departedSent") ?? []) }
        set { UserDefaults.standard.set(Array(newValue.suffix(50)), forKey: "push.departedSent") }
    }

    /// Losfahren zu einem vereinbarten Treffpunkt: allen, die ich dort treffe, Bescheid geben (Push – auch wenn
    /// ihre App gerade zu ist). In der App des Partners spielt zusätzlich der Schnipsel „ist losgefahren“.
    func announceDeparture() {
        guard let destination else { return }
        for meetup in AppModel.shared.meetups.accepted
        where meetup.coordinate.distance(to: destination.coordinate) < 300 && !departedSent.contains(meetup.id.uuidString) {
            departedSent.insert(meetup.id.uuidString)
            for partner in AppModel.shared.meetups.partners(of: meetup) {
                AppModel.shared.push.notify(.meetupDeparted, to: partner, meetupId: meetup.id)
            }
            Diag.log("Losgefahren gemeldet: \(meetup.placeName)")
        }
    }

    /// Fährt man zu einem vereinbarten Treffpunkt und verschiebt sich die Ankunft um 5 Minuten oder mehr,
    /// bekommt der Freund automatisch eine Nachricht. Danach gilt die neue Zeit als Maßstab.
    private func checkDelay(eta: Date) {
        guard MessagesStore.autoDelay, let destination else { return }
        for meetup in AppModel.shared.meetups.accepted
        where meetup.coordinate.distance(to: destination.coordinate) < 300 {
            guard let before = announcedArrival[meetup.id] else {
                announcedArrival[meetup.id] = eta
                continue
            }
            let late = eta.timeIntervalSince(before)
            guard late >= 5 * 60 else { continue }
            announcedArrival[meetup.id] = eta
            let minutes = Int((late / 60).rounded())
            let text = String(localized: "Ich komme ca. \(minutes) Min. später – neue Ankunft \(ActivityFormat.time(eta))")
            Task { await AppModel.shared.messages.send(text, to: AppModel.shared.meetups.partners(of: meetup), meetupId: meetup.id, automatic: true) }
            Diag.log("Verspätung gemeldet an \(meetup.otherName): +\(minutes) Min.")
        }
    }

    // MARK: Automatisch Bescheid geben (Ziel = aktueller Standort eines Freundes)

    /// Freund, zu dem ich fahre: zuletzt mitgeteilte Ankunft und ob „Bin gleich da“ schon raus ist
    @ObservationIgnored private var friendNotice: (id: UUID, announced: Date, soon: Bool)?

    /// Losgefahren → „Bin unterwegs zu dir – Ankunft ca. …“, ≥ 5 Min. später → neue Ankunft, 3 Min. vorher → „Bin gleich da“.
    /// Nur bei „Hinfahren“ zu einem Freund (Ziel-ID friend-…), nicht bei Inkognito; Android gleich (NavigationController).
    private func notifyFriend(eta: Date, remaining: TimeInterval) {
        guard MessagesStore.autoOnTheWay, let destination, destination.id.hasPrefix("friend-"),
              let id = UUID(uuidString: String(destination.id.dropFirst("friend-".count))),
              AppModel.shared.profile?.isIncognito != true else { return }
        let soonNow = remaining <= 180
        let text: String
        if var notice = friendNotice, notice.id == id {
            if notice.soon { return }
            if soonNow {
                text = String(localized: "Bin gleich da")
                notice.soon = true
            } else if eta.timeIntervalSince(notice.announced) >= 5 * 60 {
                let minutes = Int((eta.timeIntervalSince(notice.announced) / 60).rounded())
                text = String(localized: "Ich komme ca. \(minutes) Min. später – neue Ankunft \(ActivityFormat.time(eta))")
                notice.announced = eta
            } else { return }
            friendNotice = notice
        } else {
            friendNotice = (id, eta, soonNow)
            text = soonNow ? String(localized: "Bin gleich da")
                : String(localized: "Bin unterwegs zu dir – Ankunft ca. \(ActivityFormat.time(eta))")
        }
        Diag.log("Bescheid an Freund, zu dem ich fahre: \(text)")
        Task { await AppModel.shared.messages.send(text, to: [id], automatic: true) }
    }

    /// Modus „Bis Ankunft": Teilen endet 15 Minuten nach der geplanten Ankunft
    private func applyArrivalSharing() async {
        guard SharingMode.current == .untilArrival else { return }
        let remaining = core.navigation().currentRouteProgress?.routeProgress.durationRemaining
            ?? core.tripSession().currentNavigationRoutes?.mainRoute.route.expectedTravelTime
            ?? 3600
        await AppModel.shared.auth.setSharing(true, until: Date().addingTimeInterval(remaining + 15 * 60))
    }

    private static func friendly(_ error: Error) -> String {
        let text = error.localizedDescription.lowercased()
        if text.contains("429") || text.contains("rate") || text.contains("402") {
            return String(localized: "Das Navigationskontingent ist für diesen Monat aufgebraucht.")
        }
        if text.contains("offline") || text.contains("internet") {
            return String(localized: "Keine Internetverbindung – Route kann nicht berechnet werden.")
        }
        return String(localized: "Route konnte nicht berechnet werden.")
    }
}

extension NavigationCoordinator: NavigationViewControllerDelegate {
    nonisolated func navigationViewControllerDidDismiss(
        _ navigationViewController: NavigationViewController,
        byCanceling canceled: Bool
    ) {
        Task { @MainActor in
            self.stop()
            CarPlayController.shared.endNavigationIfNeeded()
        }
    }
}

/// Wie lange der Standort geteilt wird
enum SharingMode: String, CaseIterable, Identifiable {
    case fifteenMinutes, oneHour, untilArrival, always

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fifteenMinutes: String(localized: "15 Min.")
        case .oneHour: String(localized: "1 Std.")
        case .untilArrival: String(localized: "Bis Ankunft")
        case .always: String(localized: "Immer")
        }
    }

    /// Ende des Teilens; „Bis Ankunft“ ohne laufende Fahrt bleibt offen, bis die nächste Fahrt startet
    func until(eta: Date?) -> Date? {
        switch self {
        case .fifteenMinutes: Date().addingTimeInterval(15 * 60)
        case .oneHour: Date().addingTimeInterval(3600)
        case .untilArrival: eta.map { $0.addingTimeInterval(15 * 60) }
        case .always: nil
        }
    }

    /// Beschreibung für Fußzeile und Siri
    var explanation: String {
        switch self {
        case .fifteenMinutes: String(localized: "Das Teilen endet automatisch nach 15 Minuten.")
        case .oneHour: String(localized: "Das Teilen endet automatisch nach einer Stunde.")
        case .untilArrival: String(localized: "Das Teilen endet 15 Minuten nach der Ankunft deiner nächsten Fahrt.")
        case .always: String(localized: "Freunde sehen dich, bis du das Teilen pausierst.")
        }
    }

    static var current: SharingMode {
        get { SharingMode(rawValue: UserDefaults.standard.string(forKey: "sharing.mode") ?? "") ?? .always }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "sharing.mode") }
    }
}

extension UIApplication {
    /// Oberster sichtbarer ViewController der iPhone-Szene (nicht CarPlay)
    static func topViewController() -> UIViewController? {
        let scenes = shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var vc = scene?.windows.first { $0.isKeyWindow }?.rootViewController ?? scene?.windows.first?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        return vc
    }
}

/// Navigationskamera eine Zoomstufe näher – Autobahn, außerorts und innerorts gleichermaßen.
/// Mapbox rahmt die Strecke bis zum 7-Fachen des mittleren Kreuzungsabstands; die Hälfte davon ist genau eine
/// Zoomstufe näher, ohne die Anpassung an die Straßenart zu verlieren (04.11.).
enum NavigationZoom {
    static let lookaheadMultiplier = 3.5
    /// Wie weit die Kamera schon zur kommenden Strecke dreht. Mapbox: bis 45° – mit dem weiten Vorausblick drehte sie
    /// schon lange vor der Kurve (21.12.). 12° folgt der Fahrtrichtung, nimmt Kurven aber noch etwas mit.
    static let maxBearingLead = 12.0

    /// iPhone-Navigation (CarPlay: CarPlayController.configureCamera)
    @MainActor static func closer(_ map: NavigationMapView?) {
        guard let map, let source = map.navigationCamera.viewportDataSource as? MobileViewportDataSource else { return }
        orient(source, map: map)
        var options = source.options
        options.followingCameraOptions.intersectionDensity.averageDistanceMultiplier = lookaheadMultiplier
        options.followingCameraOptions.pitchNearManeuver.triggerDistanceToManeuver = pitchTrigger
        options.followingCameraOptions.bearingSmoothing.maximumBearingSmoothingAngle = maxBearingLead
        let range = options.followingCameraOptions.zoomRange
        options.followingCameraOptions.zoomRange = (range.lowerBound + 1)...(range.upperBound + 1)
        source.options = options
    }

    /// Norden oben oder Fahrtrichtung oben (Einstellung wie in Apple Karten)
    @MainActor static func orient(_ source: MobileViewportDataSource, map: NavigationMapView) {
        var options = source.options
        options.followingCameraOptions.bearingUpdatesAllowed = !MapPreferences.northUp
        options.followingCameraOptions.paddingUpdatesAllowed = !MapPreferences.northUp
        source.options = options
        if MapPreferences.northUp {
            var current = source.currentNavigationCameraOptions
            current.followingCamera.bearing = 0
            current.followingCamera.padding = centeredPadding(map)
            source.currentNavigationCameraOptions = current
        }
    }

    /// Norden oben: Pfeil in die Mitte. Mapbox setzt ihn sonst ins untere Drittel – sinnvoll, wenn die Karte in
    /// Fahrtrichtung zeigt, bei Norden oben aber nicht (24.11.)
    @MainActor static func centeredPadding(_ map: NavigationMapView) -> UIEdgeInsets {
        let s = map.mapView.safeAreaInsets, p = map.viewportPadding
        return UIEdgeInsets(top: s.top + p.top, left: s.left + p.left, bottom: s.bottom + p.bottom, right: s.right + p.right)
    }

    // MARK: Neigung vor Abbiegungen

    /// Statt vor Abbiegungen auf 2D zu kippen (Mapbox: auf den letzten 180 m bis 0°) nur flacher werden:
    /// über die letzten 200 m sanft von der normalen Neigung auf 25°. Die Kreuzung bleibt lesbar, die Abbiegung im
    /// Bild, und das Umkippen fällt weg (10.11.). Ausfahrten, Gabelungen, Auffahrten und das Ziel bleiben voll 3D
    /// (dort kippt auch Mapbox nicht).
    static let minimumPitch = 25.0
    static let pitchTrigger = 200.0

    /// Neigung für jetzt – nil: Mapbox überlassen (weit vor der Abbiegung, Ausnahme-Manöver oder Karte in 2D)
    static func maneuverPitch(defaultPitch: Double, progress: RouteProgress) -> Double? {
        guard defaultPitch > minimumPitch else { return nil }
        let leg = progress.currentLegProgress
        guard let upcoming = leg.upcomingStep,
              ![.continue, .merge, .takeOnRamp, .takeOffRamp, .reachFork].contains(upcoming.maneuverType),
              leg.stepIndex != leg.leg.steps.count - 2   // nächster Schritt ist das Ziel
        else { return nil }
        let d = leg.currentStepProgress.distanceRemaining
        guard d <= pitchTrigger else { return nil }
        return minimumPitch + (defaultPitch - minimumPitch) * max(0, d) / pitchTrigger
    }

    /// Auf eine iPhone-Karte anwenden (nil = Neigung wieder Mapbox überlassen)
    @MainActor static func applyManeuverPitch(_ map: NavigationMapView?, progress: RouteProgress) {
        guard let source = map?.navigationCamera.viewportDataSource as? MobileViewportDataSource else { return }
        var options = source.options
        let pitch = maneuverPitch(defaultPitch: options.followingCameraOptions.defaultPitch, progress: progress)
        guard pitch != nil || !options.followingCameraOptions.pitchUpdatesAllowed else { return }
        var current = source.currentNavigationCameraOptions
        options.followingCameraOptions.pitchUpdatesAllowed = pitch == nil
        if let pitch { current.followingCamera.pitch = pitch }
        source.options = options
        source.currentNavigationCameraOptions = current
    }

    /// Auf eine CarPlay-Karte anwenden (große Karte, Dashboard, Kombiinstrument)
    @MainActor static func applyManeuverPitch(carPlay map: NavigationMapView?, progress: RouteProgress) {
        guard let source = map?.navigationCamera.viewportDataSource as? CarPlayViewportDataSource else { return }
        var options = source.options
        let pitch = maneuverPitch(defaultPitch: options.followingCameraOptions.defaultPitch, progress: progress)
        guard pitch != nil || !options.followingCameraOptions.pitchUpdatesAllowed else { return }
        var current = source.currentNavigationCameraOptions
        options.followingCameraOptions.pitchUpdatesAllowed = pitch == nil
        if let pitch { current.followingCamera.pitch = pitch }
        source.options = options
        source.currentNavigationCameraOptions = current
    }
}

/// Waagerechte Auswahl der Sprachansagen neben dem Ansagen-Knopf; schließt nach der Wahl oder nach 5 s von selbst
@MainActor
enum VoicePicker {
    private static weak var open: UIView?

    static func toggle(next anchor: UIView, in host: UIView, changed: @escaping () -> Void) {
        if let open { open.removeFromSuperview(); return }
        let pill = UIStackView()
        pill.axis = .horizontal
        pill.spacing = 4
        pill.isLayoutMarginsRelativeArrangement = true
        pill.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
        pill.backgroundColor = MeeterzNavigationLook.panel
        pill.layer.cornerRadius = 25
        pill.layer.borderWidth = 1
        pill.layer.borderColor = MeeterzNavigationLook.stroke.resolvedColor(with: host.traitCollection).cgColor
        pill.layer.shadowOpacity = 0.25
        pill.layer.shadowRadius = 4
        pill.layer.shadowOffset = CGSize(width: 0, height: 2)
        let current = MeeterzSpeechSynthesizer.shared.mode
        for mode in MeeterzSpeechSynthesizer.VoiceMode.allCases {
            let option = UIButton(type: .system)
            option.setImage(UIImage(systemName: mode.symbol), for: .normal)
            option.accessibilityLabel = mode.title
            if mode == current { option.accessibilityTraits.insert(.selected) }
            option.layer.cornerRadius = 21
            option.tintColor = mode == current ? .white : MeeterzNavigationLook.accent
            option.backgroundColor = mode == current ? MeeterzNavigationLook.accent : .clear
            option.widthAnchor.constraint(equalToConstant: 42).isActive = true
            option.heightAnchor.constraint(equalToConstant: 42).isActive = true
            option.addAction(UIAction { [weak pill] _ in
                pill?.removeFromSuperview()
                MeeterzSpeechSynthesizer.shared.mode = mode
                changed()
            }, for: .touchUpInside)
            pill.addArrangedSubview(option)
        }
        pill.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(pill)
        NSLayoutConstraint.activate([
            pill.trailingAnchor.constraint(equalTo: anchor.leadingAnchor, constant: -8),
            pill.centerYAnchor.constraint(equalTo: anchor.centerYAnchor),
        ])
        open = pill
        UIAccessibility.post(notification: .layoutChanged, argument: pill.arrangedSubviews.first)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak pill] in pill?.removeFromSuperview() }
    }
}

private nonisolated(unsafe) var voiceObserverKey: UInt8 = 0
/// Meldet den Beobachter ab, sobald der Knopf (mit der Navigationsansicht) verschwindet
private final class Unobserve {
    let token: NSObjectProtocol
    init(_ token: NSObjectProtocol) { self.token = token }
    deinit { NotificationCenter.default.removeObserver(token) }
}
