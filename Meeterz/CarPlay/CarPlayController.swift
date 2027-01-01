import Foundation
import UIKit
import Combine
import CarPlay
import CoreLocation
import MapboxDirections
import MapboxNavigationCore
import MapboxNavigationUIKit
import MapboxMaps
import MapKit
import Contacts

/// CarPlay-Szene. Wird über Info.plist (UIApplicationSceneManifest) eingebunden.
final class CarPlaySceneDelegate: NSObject, CPTemplateApplicationSceneDelegate {
    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController,
        to window: CPWindow
    ) {
        MainActor.assumeIsolated {
            CarPlayController.shared.connect(scene: templateApplicationScene, interfaceController: interfaceController, window: window)
        }
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnect interfaceController: CPInterfaceController,
        from window: CPWindow
    ) {
        MainActor.assumeIsolated {
            CarPlayController.shared.disconnect(scene: templateApplicationScene, interfaceController: interfaceController, window: window)
        }
    }

    /// Zurück aus einer anderen App (z. B. Musik): Karte sofort auf den jetzigen Standort, statt hinterherzufahren
    func sceneWillEnterForeground(_ scene: UIScene) {
        MainActor.assumeIsolated {
            CarPlayController.shared.catchUpCamera()
            // Vom Dashboard aus der Mitfahrer-Frage geöffnet: Frage erneut zeigen (die erste ist nach 20 s weg)
            CarPlayDashboard.shared.reaskPassengerIfOpen()
            CarPlayController.shared.resumeSuggestionIfHidden()
        }
    }

    /// Vom Dashboard geöffnet (meeterz://carplay/route): die große Ansicht ist jetzt vorn – Fahrt starten
    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        MainActor.assumeIsolated {
            guard URLContexts.contains(where: { $0.url.host == "carplay" }) else { return }
            CarPlayController.shared.consumeDashboardRequest()
        }
    }
}

/// Karte mit Freunden, Navigation (über Mapbox CarPlayManager), Freundesliste als Ziele.
@MainActor
final class CarPlayController: NSObject {
    static let shared = CarPlayController()

    private(set) var isConnected = false
    private var friendsVisible = true
    /// Bis wann keine Hinweise auf der Karte erscheinen (siehe alertTemplate)
    var alertsPausedUntil = Date.distantPast
    var passengerBlockedLogAt = Date.distantPast
    /// Ende der letzten Routenführung (Mitfahrer-Frage erst mit Abstand dazu)
    var navigationEndedAt = Date.distantPast
    private var _lastMapInteraction = Date.distantPast
    private var userPanning = false
    private var browseOverlay: FriendOverlay?
    private var navigationOverlay: FriendOverlay?
    /// Beobachter der Navigationskarte (enden mit der Navigation)
    private var navSubscriptions = Set<AnyCancellable>()
    private var shownInvites = Set<UUID>()
    private var searchTask: Task<Void, Never>?
    private var searchCompletion: (([CPListItem]) -> Void)?
    /// Apple-Flyover-Karte über der Mapbox-Karte (abschaltbar in den iPhone-Einstellungen)
    private var flyover: CarPlayFlyoverMirror?
    private var browseRecenter: Task<Void, Never>?
    private var navRecenter: Task<Void, Never>?
    private var threeDMapButton: CPMapButton?
    /// Meldet, ob das Auto Tastatur oder Listen gerade sperrt (Diagnose für die Suche)
    private var session: CPSessionConfiguration?
    /// Mit +/− gewählter Zoom während der Fahrt (nil = Mapbox rahmt automatisch); gilt bis zum Ende der Fahrt
    private var navZoom: Double?
    /// Fahrer hat die Routenübersicht gewählt – bleibt, auch wenn er darin die Karte verschiebt
    private var overviewChosen = false
    /// Tempowarnung (siehe CarPlayExtras.swift)
    var speedTimer: Timer?
    /// Offene Frage „schnellere Route?“ – wird genau einmal beantwortet
    var fasterRouteAnswer: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?
    /// Wann zuletzt die Ankunft eines Freundes am selben Ziel gemeldet wurde (je Freund)
    var friendArrivalAnnounced: [UUID: (eta: Date, at: Date)] = [:]

    // MARK: 3D und Kamera

    /// 3D (geneigte Karte) auf CarPlay; Standard an
    private var threeD: Bool {
        get { Self.threeDEnabled }
        set { MapPreferences.setThreeD(newValue) }   // gemeinsam mit der iPhone-Karte
    }

    /// 2D/3D wurde umgeschaltet (hier oder auf dem iPhone): Kameras und Dashboard nachziehen
    func applyThreeD() {
        CarPlayDashboard.shared.applyMapType()   // Dashboard und Kombiinstrument folgen der Einstellung
        CarPlayDashboard.cluster.applyMapType()
        guard isConnected else { return }
        configureCamera(browseMap, navigating: false)
        configureCamera(navMap, navigating: true)
    }
    static var threeDEnabled: Bool { UserDefaults.standard.object(forKey: "carplay.3d") as? Bool ?? true }

    /// Neigung für 3D. MapKit (Flyover) übernimmt sie 1:1 von der Mapbox-Kamera; das Dashboard nutzt dieselbe.
    /// Vorher 65°: zusammen mit dem weiten Zoom auf der Autobahn sah man Horizont und Himmel (Fahrt am 27.10.).
    static let tilt3D: Double = 53

    /// Zoombereich während der Navigation. Mapbox zoomt weiter selbst (auf der Autobahn weiter heraus, vor Abbiegungen
    /// heran); manueller Zoom hat Vorrang. Mapbox' Vorgabe (ab 10,5) ging aber bis auf Stadtgröße – mit der Neigung
    /// sah man dann Himmel. Die Untergrenze 13,5 hält die Autobahn im Blick, ohne bis zum Horizont zu reichen.
    /// 04.11.: überall eine Stufe näher (vorher 13,5…17,5)
    static let navigationZoomRange: ClosedRange<Double> = 14.5...18.5

    /// Zoom außerhalb der Fahrt (mit +/− gewählt, bleibt gespeichert)
    var browseZoom: Double {
        get {
            // 04.11.: freie Fahrt eine Stufe näher – auch ein schon gespeicherter Wert (einmalig)
            let d = UserDefaults.standard
            if !d.bool(forKey: "carplay.zoom.closer"), let old = d.object(forKey: "carplay.zoom") as? Double {
                d.set(min(old + 1, 19), forKey: "carplay.zoom")
            }
            d.set(true, forKey: "carplay.zoom.closer")
            return d.object(forKey: "carplay.zoom") as? Double ?? 17.5
        }
        set { UserDefaults.standard.set(newValue, forKey: "carplay.zoom") }
    }

    /// Zoom der großen Karte gerade (Dashboard zeigt denselben Ausschnitt)
    var displayedZoom: Double {
        if let map = displayedMap, map.window != nil { return map.mapView.mapboxMap.cameraState.zoom }
        return browseZoom
    }

    /// Tag oder Nacht der großen Karte – Mapbox wählt das nach Sonnenstand und dem Erscheinungsbild von CarPlay.
    /// Das Dashboard übernimmt es (sein eigenes Fenster meldet immer „dunkel“).
    /// Im Hintergrund zeichnet iOS keine Karte – zurück im Vordergrund stand sie noch am alten Ort und fuhr dem
    /// Standort sichtbar hinterher (24.11.). Darum ohne Animation auf den jetzigen Standort springen; die Kamera
    /// folgt danach wie gewohnt. Nur wenn sie mir folgt (nicht, wenn man die Karte gerade verschoben hat).
    func catchUpCamera() {
        for map in [navMap, browseMap].compactMap({ $0 }) { CameraCatchUp.jump(map) }
    }

    /// Tag/Nacht der Karte, die gerade zu sehen ist. Vorher immer die der Auswahlkarte – während der Fahrt hat die
    /// Navigationskarte aber ihren eigenen Stilwechsler, und das Dashboard war hell, die große Karte dunkel (28.12.)
    var mapStyleType: StyleType? {
        if let nav = manager.carPlayNavigationViewController, nav.navigationMapView?.window != nil,
           let type = nav.styleManager?.currentStyleType { return type }
        return manager.carPlayMapViewController?.styleManager?.currentStyleType
    }

    /// Rand der Browse-Karte vor der Routenvorschau (danach wiederherstellen)
    private var previewPaddingBefore: UIEdgeInsets?
    /// Gerade gezeigte Vorschau (für „Übersicht“)
    private var previewRoutes: NavigationRoutes?

    private var browseMap: NavigationMapView? { manager.carPlayMapViewController?.navigationMapView }
    private var navMap: NavigationMapView? { manager.carPlayNavigationViewController?.navigationMapView }
    /// Die Mapbox-Karte, die gerade auf dem Autodisplay zu sehen ist
    var displayedMap: NavigationMapView? {
        if let nav = navMap, nav.window != nil { return nav }
        return browseMap
    }

    /// Stellt Neigung und Zoom der Folgekamera ein.
    ///
    /// Ursache für „3D tut nichts“ und „Zoom springt zurück“: Ohne Route rechnet Mapbox die Folgekamera bei jedem
    /// Standort-Update neu – Neigung immer 0° und Zoom fest aus 1700 m Höhe; `defaultPitch` gilt nur mit Route.
    /// Darum außerhalb der Fahrt Neigung und Zoom selbst vorgeben und Mapbox das Überschreiben verbieten.
    func configureCamera(_ navigationMapView: NavigationMapView?, navigating: Bool) {
        guard let camera = navigationMapView?.navigationCamera,
              let source = camera.viewportDataSource as? CarPlayViewportDataSource else { return }
        let pitch = threeD ? Self.tilt3D : 0
        var options = source.options
        var current = source.currentNavigationCameraOptions
        options.followingCameraOptions.defaultPitch = pitch
        // Norden oben: Mapbox darf die Kamera nicht mehr drehen, sie bleibt bei 0°
        options.followingCameraOptions.bearingUpdatesAllowed = !MapPreferences.northUp
        // … und der Pfeil in die Mitte statt ins untere Drittel
        options.followingCameraOptions.paddingUpdatesAllowed = !MapPreferences.northUp
        if MapPreferences.northUp, let map = navigationMapView {
            current.followingCamera.bearing = 0
            current.followingCamera.padding = NavigationZoom.centeredPadding(map)
        }
        if navigating {
            // Mit Route: Mapbox neigt (flacher vor Abbiegungen) und rahmt den Zoom – außer der Fahrer hat selbst gezoomt
            options.followingCameraOptions.pitchUpdatesAllowed = true
            options.followingCameraOptions.zoomUpdatesAllowed = navZoom == nil
            options.followingCameraOptions.zoomRange = Self.navigationZoomRange
            options.followingCameraOptions.intersectionDensity.averageDistanceMultiplier = NavigationZoom.lookaheadMultiplier
            options.followingCameraOptions.pitchNearManeuver.triggerDistanceToManeuver = NavigationZoom.pitchTrigger
            options.followingCameraOptions.bearingSmoothing.maximumBearingSmoothingAngle = NavigationZoom.maxBearingLead
            if let navZoom { current.followingCamera.zoom = navZoom }
        } else {
            options.followingCameraOptions.pitchUpdatesAllowed = false
            options.followingCameraOptions.zoomUpdatesAllowed = false
            current.followingCamera.pitch = pitch
            current.followingCamera.zoom = browseZoom
        }
        source.options = options
        source.currentNavigationCameraOptions = current   // folgt die Kamera, übernimmt sie das sofort
        if camera.currentCameraState != .following { camera.update(cameraState: .following) }
    }

    /// Vor Abbiegungen/Ausfahrten näher heranzoomen (ManeuverGuidance). nil = Zoom wieder Mapbox überlassen.
    /// Ist die Karte schon so nah oder näher, bleibt sie, wie sie ist.
    private func setManeuverZoom(_ target: Double?) {
        guard navZoom == nil, let map = navMap,
              let source = map.navigationCamera.viewportDataSource as? CarPlayViewportDataSource else { return }
        var options = source.options
        var current = source.currentNavigationCameraOptions
        if let target {
            guard map.mapView.mapboxMap.cameraState.zoom < target - 0.1 else { return }
            options.followingCameraOptions.zoomUpdatesAllowed = false
            current.followingCamera.zoom = target
        } else {
            options.followingCameraOptions.zoomUpdatesAllowed = true
        }
        source.options = options
        source.currentNavigationCameraOptions = current
    }

    private func toggleThreeD() {
        lastMapInteraction = Date()
        threeD.toggle()   // zieht über applyThreeD() Kameras und Dashboard nach
    }

    /// Menü „Kartenansicht“
    private func showMapStyleMenu() {
        lastMapInteraction = Date()
        let d = UserDefaults.standard
        let flyover = CarPlayFlyoverMirror.chosen   // auch während der Navigation (da gilt Satellit) die Wahl zeigen
        let satellite = d.object(forKey: "carplay.satellite") as? Bool ?? true
        let current = flyover ? "flyover" : (satellite ? "satellite" : "classic")
        let check = UIImage(systemName: "checkmark")
        let config = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)

        func styleItem(_ key: String, _ title: String, _ symbol: String) -> CPListItem {
            let item = CPListItem(text: title, detailText: nil, image: UIImage(systemName: symbol, withConfiguration: config),
                                  accessoryImage: key == current ? check : nil, accessoryType: .none)
            item.handler = { [weak self] _, done in
                _ = self
                MapPreferences.setStyle(MapPreferences.Style(rawValue: key) ?? .satellite)   // gilt auch auf dem iPhone
                done()
                CarPlayUI.shared.pop(animated: true)
            }
            return item
        }
        func viewItem(_ three: Bool) -> CPListItem {
            let item = CPListItem(text: three ? "3D" : "2D", detailText: three ? String(localized: "Geneigt, mit Gebäuden") : String(localized: "Von oben"),
                                  image: UIImage(systemName: three ? "view.3d" : "map", withConfiguration: config),
                                  accessoryImage: threeD == three ? check : nil, accessoryType: .none)
            item.handler = { [weak self] _, done in
                if let self, threeD != three { toggleThreeD() }
                done()
                CarPlayUI.shared.pop(animated: true)
            }
            return item
        }
        func orientItem(_ north: Bool) -> CPListItem {
            let item = CPListItem(text: north ? String(localized: "Norden oben") : String(localized: "Fahrtrichtung oben"), detailText: nil,
                                  image: UIImage(systemName: north ? "location.fill" : "location.north.line.fill", withConfiguration: config),
                                  accessoryImage: MapPreferences.northUp == north ? check : nil, accessoryType: .none)
            item.handler = { _, done in
                MapPreferences.setNorthUp(north)
                done()
                CarPlayUI.shared.pop(animated: true)
            }
            return item
        }
        let template = CPListTemplate(title: String(localized: "Kartenansicht"), sections: [
            CPListSection(items: [styleItem("satellite", String(localized: "Satellit"), "globe.europe.africa.fill"),
                                  styleItem("classic", String(localized: "Klassisch"), "map.fill"),
                                  styleItem("flyover", String(localized: "Apple Flyover (nur freie Fahrt)"), "building.2.fill")],
                          header: String(localized: "Karte"), sectionIndexTitle: nil),
            CPListSection(items: [viewItem(true), viewItem(false)], header: String(localized: "Ansicht"), sectionIndexTitle: nil),
            // CarPlay erlaubt nur vier Kartenknöpfe – die Ausrichtung sitzt deshalb hier statt in einem eigenen Knopf
            CPListSection(items: [orientItem(false), orientItem(true)], header: String(localized: "Ausrichtung"), sectionIndexTitle: nil),
        ])
        CarPlayUI.shared.push(template, animated: true)
    }

    /// +/−: ändert den Zoom der Folgekamera statt die Kamera anzuhalten – so springt nichts zurück
    /// Flyover kann nicht so nah heran wie Mapbox – dort weniger weit hineinzoomen lassen
    private var maxZoom: Double { CarPlayFlyoverMirror.isEnabled ? 17.5 : 19 }

    private func zoom(by delta: Double) {
        lastMapInteraction = Date()
        if manager.currentActivity == .navigating, let map = navMap {
            overviewChosen = false
            refreshFriends()
            let now = navZoom ?? map.mapView.mapboxMap?.cameraState.zoom ?? 16
            navZoom = min(max(now + delta, 10), maxZoom)
            configureCamera(map, navigating: true)
        } else {
            browseZoom = min(max(browseZoom + delta, 10), maxZoom)
            configureCamera(browseMap, navigating: false)
        }
    }

    /// Die vier Kartenknöpfe (CarPlay erlaubt höchstens vier): Freunde (bzw. Ortungspfeil, wenn weggeschoben),
    /// Kartenansicht, +, −.
    private func mapButtons() -> [CPMapButton] {
        let config = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        // Kartenansicht: Stil (Satellit/Klassisch/Flyover) und 2D/3D in einem Menü – wie in der App
        let three = CPMapButton { [weak self] _ in self?.showMapStyleMenu() }
        three.image = UIImage(systemName: "square.3.layers.3d", withConfiguration: config)
        threeDMapButton = three
        let plus = CPMapButton { [weak self] _ in self?.zoom(by: 1) }
        plus.image = UIImage(systemName: "plus", withConfiguration: config)
        let minus = CPMapButton { [weak self] _ in self?.zoom(by: -1) }
        minus.image = UIImage(systemName: "minus", withConfiguration: config)
        // Weggeschoben: statt Freunde der Ortungspfeil, der zurück zum Standort holt (ohne Route kein Rücksprung von selbst)
        return [mapDetached ? followButton() : friendsButton(), three, plus, minus]
    }

    /// Ortungspfeil: Karte folgt wieder dem eigenen Standort (aus Übersicht oder nach Verschieben)
    private func followButton() -> CPMapButton {
        let button = CPMapButton { [weak self] _ in
            guard let self, let camera = displayedMap?.navigationCamera else { return }
            overviewChosen = false
            camera.update(cameraState: .following)
            refreshFriends()
            refreshFollowButton(force: true)
        }
        button.image = UIImage(systemName: "location.north.line.fill",
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold))
        return button
    }

    /// Folgt die sichtbare Karte gerade nicht dem Standort (Übersicht oder von Hand verschoben)?
    private var mapDetached: Bool {
        switch manager.currentActivity {
        case .navigating: return overviewChosen || navMap?.navigationCamera.currentCameraState == .idle
        case .browsing: return browseMap?.navigationCamera.currentCameraState == .idle
        default: return false
        }
    }
    private var shownDetached: Bool?

    /// Ersten Kartenknopf tauschen, wenn sich „folgt / folgt nicht“ geändert hat
    private func refreshFollowButton(force: Bool = false) {
        let detached = mapDetached
        guard force || detached != shownDetached,
              let template = (manager.interfaceController?.topTemplate as? CPMapTemplate)
                ?? (manager.interfaceController?.rootTemplate as? CPMapTemplate) else { return }
        switch manager.currentActivity {
        case .navigating: template.mapButtons = navigationMapButtons()
        case .browsing: template.mapButtons = mapButtons()
        default: return
        }
        shownDetached = detached
    }

    /// Während der Fahrt: Übersicht statt Freunde-Knopf (Freunde-Einstellung gilt weiter, in der Übersicht ausgeblendet)
    private func navigationMapButtons() -> [CPMapButton] {
        if voicePickerOpen { return voiceOptionButtons() }
        var buttons = mapButtons()
        // Übersicht aktiv oder Karte verschoben: an derselben Stelle der Ortungspfeil zurück zur Abbiegeführung
        if mapDetached { buttons[0] = followButton(); return buttons }
        let overview = CPMapButton { [weak self] _ in
            guard let self, let camera = navMap?.navigationCamera else { return }
            overviewChosen = true
            camera.update(cameraState: .overview)
            refreshFriends()
            refreshFollowButton(force: true)
        }
        overview.image = UIImage(systemName: "point.topleft.down.to.point.bottomright.curvepath",
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold))
        buttons[0] = overview
        return buttons
    }

    /// Kehrt nach 4 s zum Standort zurück, wenn man die Karte von Hand weggeschoben hat.
    /// Nur dann: In Routenvorschau und Routenübersicht bleibt die Kamera, wo sie ist.
    /// Letzte Bedienung der Karte (Verschieben, Zoom, 3D) und ob gerade verschoben wird
    private var lastMapInteraction: Date {
        get { _lastMapInteraction }
        set { _lastMapInteraction = newValue }
    }

    /// Beim Start: mich und meine Freunde (bis 200 km) im Bild statt des Globus, den Mapbox zeigt, bis die Folgekamera
    /// einen Standort hat (17.11.). Sobald es losgeht (> 10 km/h), folgt die Karte wie gewohnt.
    private func frameStart(_ map: NavigationMapView) {
        startFrame?.cancel()
        startFrame = Task { @MainActor [weak self, weak map] in
            var here = AppModel.shared.location.lastLocation
            for _ in 0..<40 where here == nil {
                try? await Task.sleep(for: .milliseconds(500))
                here = AppModel.shared.location.lastLocation
            }
            // Erst wenn der Kartenstil geladen ist und die Karte eine Größe hat: Beim Laden setzt Mapbox die Kamera auf den
            // Stil-Standard (Zoom ~3, ganze Welt) und bricht dabei unsere Fahrt ab – daher stand die Karte beim Einsteigen
            // fast immer auf der Weltkarte (Diagnose 17.–20.11.: „große Karte 3.3“ nach 5 s, nur selten 16.5).
            if let map {
                for _ in 0..<100 where !(map.mapView.mapboxMap.isStyleLoaded && map.mapView.bounds.width > 0) {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            guard let self, let map, let me = here?.coordinate, !Task.isCancelled, previewRoutes == nil,
                  manager.currentActivity == nil || manager.currentActivity == .browsing else { return }
            @MainActor func nearbyFriends() -> [CLLocationCoordinate2D] {
                friendsShown ? AppModel.shared.friendsOnMap.map(\.position.coordinate).filter { $0.distance(to: me) < 200_000 } : []
            }
            @MainActor func frame(_ friends: [CLLocationCoordinate2D]) {
                let pitch = threeD ? Self.tilt3D : 0
                if friends.isEmpty {
                    map.mapView.camera.ease(to: CameraOptions(center: me, zoom: browseZoom, bearing: 0, pitch: pitch), duration: 0.8)
                } else if let camera = try? map.mapView.mapboxMap.camera(
                    for: [me] + friends, camera: CameraOptions(bearing: 0, pitch: 0),
                    coordinatesPadding: UIEdgeInsets(top: 60, left: 60, bottom: 60, right: 60), maxZoom: browseZoom, offset: nil) {
                    map.mapView.camera.ease(to: camera, duration: 0.8)
                }
                Diag.log("CarPlay-Start: Karte zeigt mich\(friends.isEmpty ? "" : " und \(friends.count) Freunde") (Stil geladen: \(map.mapView.mapboxMap.isStyleLoaded))")
            }
            map.navigationCamera.stop()
            let framedAt = Date()
            var withFriends = !nearbyFriends().isEmpty
            frame(nearbyFriends())
            refreshFollowButton(force: true)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                // Auch nicht bei offener Routenvorschau (iOS 27: eigenes Fenster, CarPlay meldet dabei weiter „browsing“) –
                // sonst rahmte das Nachrahmen mit Freunden die Vorschau weit heraus (23.12.)
                guard manager.currentActivity == nil || manager.currentActivity == .browsing, previewRoutes == nil else { return }
                // Start im Hintergrund: Freunde kommen erst ein paar Sekunden nach der Anmeldung (Diagnose 21.11.:
                // „Sitzung nach 1.6 s, 0 Freunde“) – dann einmal mit ihnen nachrahmen, solange niemand die Karte bewegt hat
                if !withFriends, Date().timeIntervalSince(framedAt) < 30, lastMapInteraction < framedAt, !nearbyFriends().isEmpty {
                    withFriends = true
                    frame(nearbyFriends())
                }
                if (AppModel.shared.location.lastLocation?.speed ?? 0) > 3 {
                    map.navigationCamera.update(cameraState: .following)
                    refreshFollowButton(force: true)
                    return
                }
            }
        }
    }
    private var startFrame: Task<Void, Never>?

    private func startAutoRecenter(_ navigationMapView: NavigationMapView) -> Task<Void, Never> {
        Task { @MainActor [weak self, weak navigationMapView] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let camera = navigationMapView?.navigationCamera else { return }
                refreshFollowButton()
                // Von selbst zurück nur während der Navigation (nicht in der Übersicht). Ohne Route bleibt die Karte,
                // wo man sie hingeschoben hat – zurück geht es über den Ortungspfeil (wie auf dem iPhone).
                // Erst zurück, wenn 15 s lang niemand die Karte bewegt hat.
                let returnToMe = manager.currentActivity == .navigating && !overviewChosen
                guard camera.currentCameraState == .idle, returnToMe, !userPanning,
                      Date().timeIntervalSince(lastMapInteraction) >= 15 else { continue }
                camera.update(cameraState: .following)
            }
        }
    }

    /// Routenvorschau oder Routenübersicht während der Fahrt: dann keine Freunde auf der Karte
    private var showsRouteOverview: Bool {
        manager.currentActivity == .previewing
            || (manager.currentActivity == .navigating
                && overviewChosen)
    }

    private var friendsShown: Bool { friendsVisible && !showsRouteOverview }

    /// Leiste und Kartenknöpfe nach ein paar Sekunden ausblenden – mit und ohne Route, Tippen holt sie zurück.
    /// (Standard bei CarPlay: Leiste blendet aus, Kartenknöpfe bleiben stehen.)
    /// Nicht in der Routenvorschau: Dort sitzt „Zurück“ (Vorschlag ablehnen) in der Leiste – nach einem Tipp auf die
    /// Karte war er weg (24.11.).
    private func autoHideButtons() {
        for case let template as CPMapTemplate in manager.interfaceController?.templates ?? [] { Self.autoHide(template) }
    }

    /// Vorschau-Vorlage (eigene, mit „Zurück“) nie ausblenden, sonst Leiste und Knöpfe nach ein paar Sekunden weg
    static func autoHide(_ template: CPMapTemplate) {
        let hide = template.backButton == nil
        template.automaticallyHidesNavigationBar = hide
        template.hidesButtonsWithNavigationBar = hide
    }

    func refreshFriendsAfterPassengerChange() {
        refreshFriends()
        CarPlayDashboard.shared.updateShortcuts()
    }

    private func refreshFriends() {
        browseOverlay?.refresh()
        navigationOverlay?.refresh()
        flyover?.refreshFriends()
    }

    lazy var manager: CarPlayManager = {
        let m = CarPlayManager(navigationProvider: navigationProvider, styles: NavigationStyles.carPlay())
        m.delegate = self
        return m
    }()

    func connect(scene: CPTemplateApplicationScene, interfaceController: CPInterfaceController, window: CPWindow) {
        DriveHealth.shared.start()
        AppModel.shared.startWithoutPhoneUI("CarPlay")
        manager.delegate = self
        // Lädt das Auto schon (z. B. CarPlay an der Säule neu verbunden): Ladeanzeige zeigen, sobald die Karte steht
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if ChargingSession.shared.active { CarPlayChargingOverlay.shared.show() }
        }
        manager.templateApplicationScene(scene, didConnect: interfaceController, to: window)
        isConnected = true
        AppModel.shared.push.setInCar(true)   // Pushes zeigt jetzt CarPlay (22.12.)
        let config = CPSessionConfiguration(delegate: self)
        session = config
        Diag.log("CarPlay verbunden, vom Auto gesperrt: \(Self.describe(config.limitedUserInterfaces)), Standort präzise: \(CLLocationManager().accuracyAuthorization == .fullAccuracy), letzte Genauigkeit: \(Int(AppModel.shared.location.lastLocation?.horizontalAccuracy ?? -1)) m")
        AppModel.shared.location.setCarPlay(true)
        NavigationLiveActivityController.shared.end()   // im Auto nur die CarPlay-Anzeige, keine doppelte Kachel
        AppModel.shared.parking.clear()                  // wieder im Auto: alter Parkplatz ist erledigt
        watchInvites()
        startSpeedWarning()
        startFreezeWatch()
        CarPlayTimeline.shared.start()
        // Läuft auf dem iPhone schon eine Navigation, übernimmt CarPlay sie – sonst wie Apple Karten ein Ziel vorschlagen
        if AppModel.shared.navigation.isNavigating {
            beginNavigationIfConnected()
        } else {
            RouteSuggestions.shared.driveStart = nil
            RouteSuggestions.shared.navigatedThisDrive = false   // neue Fahrt (eine Navigation nur am iPhone davor zählt nicht)
            offerRouteSuggestion()
        }
    }

    func disconnect(scene: CPTemplateApplicationScene, interfaceController: CPInterfaceController, window: CPWindow) {
        presentedSuggestions = []
        AppModel.shared.push.setInCar(false)   // wieder Pushes aufs Handy
        DriveHealth.shared.stop()
        Passengers.shared.reset()   // Fahrt vorbei: Mitfahrer wieder sichtbar
        RouteSuggestions.shared.newDrive()
        CarPlayUI.shared.reset()
        CarPlayChargingOverlay.shared.hide()
        CarPlayTimeline.shared.stop()
        browseOverlay?.stop()
        navigationOverlay?.stop()
        browseOverlay = nil
        navigationOverlay = nil
        navSubscriptions.removeAll()
        browseRecenter?.cancel(); browseRecenter = nil
        navRecenter?.cancel(); navRecenter = nil
        flyover?.detach(); flyover = nil
        manager.templateApplicationScene(scene, didDisconnect: interfaceController, from: window)
        manager.delegate = nil
        session = nil
        stopSpeedWarning()
        freezeWatch?.invalidate(); freezeWatch = nil
        isConnected = false
        // Freie Fahrt lief nur für die CarPlay-Karte (siehe NavigationCoordinator.stop) – ohne Route wieder anhalten
        AppModel.shared.navigation.idleIfUnused()
        // Ausgestiegen: Parkplatz merken (vor setCarPlay, das den Standort in den Sparmodus schaltet)
        // Nur im Stand: Trennt sich CarPlay während der Fahrt (Kabel, Funkloch), wurde mitten auf der Straße ein Parkplatz
        // gemerkt (02.12., 17:01). Echtes Parken melden außerdem das Auto und die Bewegungserkennung.
        if let here = AppModel.shared.location.lastLocation {
            if here.speed > 2 { Diag.log("CarPlay während der Fahrt getrennt (\(Int(here.speed * 3.6)) km/h) – kein Parkplatz") }
            else { AppModel.shared.parking.save(here) }
        }
        AppModel.shared.location.setCarPlay(false)
        // Läuft die Fahrt weiter (z. B. zu Fuß das letzte Stück), übernimmt wieder die Live-Aktivität auf dem iPhone
        let nav = AppModel.shared.navigation
        nav.carPlayDisconnectedDuringDrive()
        if nav.isNavigating {
            NavigationLiveActivityController.shared.start(destinationName: nav.destination?.name,
                                                          destination: nav.destination?.coordinate)
        }
        searchTask?.cancel()
        searchTask = nil
        searchCompletion = nil
    }

    func beginNavigationIfConnected() {
        guard isConnected, manager.currentActivity != .navigating,
              let location = AppModel.shared.location.lastLocation
        else { return }
        pauseAlerts()   // Mapbox tauscht gleich die Ansicht
        manager.beginNavigationWithCarPlay(using: location.coordinate)
    }

    /// Am Ziel angekommen, ohne dass Mapbox es gemerkt hat (z. B. am Haus vorbei zur Parkplatzsuche): wie Mapbox' Ankunft
    /// beenden – nicht als Abbruch
    func endNavigationAtDestination() {
        guard isConnected, let navigation = manager.carPlayNavigationViewController else { return }
        pauseAlerts()
        navigation.exitNavigation(byCanceling: false)
    }

    func endNavigationIfNeeded() {
        // Nicht nur bei „navigating“: liegt eine Vorschau über der Fahrt, meldet Mapbox „previewing“ – die Navigation
        // in CarPlay lief dann ohne Führung weiter, während das iPhone schon beendet hatte (03.11.)
        guard isConnected, let navigation = manager.carPlayNavigationViewController else { return }
        pauseAlerts()   // Mapbox tauscht gleich die Ansicht
        Diag.log("CarPlay-Navigation wird mit dem iPhone beendet (Zustand: \(manager.currentActivity.map { "\($0)" } ?? "–"))")
        navigation.exitNavigation(byCanceling: true)
    }

    // MARK: Freunde-Schaltfläche und Freundesliste

    private func friendsButton() -> CPMapButton {
        let button = CPMapButton { [weak self] _ in self?.showFriendsMenu() }
        let symbol = friendsVisible ? "person.2.fill" : "person.2.slash"
        button.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold))
        return button
    }

    /// Alle Freunde ein-/ausblenden (Symbol des Kartenknopfs mit umschalten)
    func setAllFriendsVisible(_ visible: Bool) {
        friendsVisible = visible
        refreshFriends()
        let controller = manager.interfaceController
        if let template = (controller?.rootTemplate as? CPMapTemplate) {
            template.mapButtons = manager.currentActivity == .navigating ? navigationMapButtons() : mapButtons()
        }
    }

    var allFriendsVisible: Bool { friendsVisible }

    /// Kurz zum Freund schwenken, nach 8 s zurück zu mir
    func focusFriend(_ coordinate: CLLocationCoordinate2D) {
        guard let map = displayedMap else { return }
        map.navigationCamera.stop()
        map.mapView.camera.ease(to: CameraOptions(center: coordinate, zoom: 15, bearing: 0, pitch: 0), duration: 0.8)
        // Ohne Route bleibt der Freund im Bild, bis man den Ortungspfeil tippt; in der Navigation nach 8 s zurück
        refreshFollowButton(force: true)
        guard manager.currentActivity == .navigating else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            map.navigationCamera.update(cameraState: .following)
        }
    }

    /// Ziele aus Meeterz: vereinbarte Treffpunkte und Freunde
    private func destinationsTemplate() -> CPListTemplate {
        let model = AppModel.shared

        let meetupItems: [CPListItem] = model.meetups.accepted.map { meetup in
            let item = CPListItem(text: meetup.placeName, detailText: String(localized: "Treffen mit \(meetup.incoming ? meetup.withText : meetup.otherName)"))
            item.handler = { [weak self] _, completion in
                self?.preview(to: meetup.coordinate, name: meetup.placeName, completion: completion)
            }
            return item
        }

        let friendItems: [CPListItem] = model.friendsOnMap.map { item in
            let route = model.routes.friendRoutes[item.friend.friendId]
            let detail = route.flatMap { r in r.destinationName.map { String(localized: "Unterwegs nach \($0)") } } ?? String(localized: "Zum aktuellen Standort")
            let listItem = CPListItem(text: item.friend.displayName, detailText: detail)
            listItem.handler = { [weak self] _, completion in
                self?.preview(to: item.position.coordinate, name: item.friend.displayName, completion: completion)
            }
            return listItem
        }

        let inviteItems: [CPListItem] = model.meetups.incomingPending.map { meetup in
            let item = CPListItem(text: meetup.placeName, detailText: String(localized: "Einladung von \(meetup.otherName)"))
            item.handler = { [weak self] _, completion in
                self?.presentInvite(meetup)
                completion()
            }
            return item
        }

        // Wie bei Apple Karten ganz oben: Zuhause, Arbeit und eigene Favoriten mit Symbol
        let favorites = model.favorites
        let favoriteItems: [CPListItem] = ([favorites.home, favorites.work].compactMap { $0 } + favorites.others).map { fav in
            let item = CPListItem(text: fav.label, detailText: fav.address,
                                  image: UIImage(systemName: fav.symbol,
                                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .semibold)))
            item.handler = { [weak self] _, completion in
                self?.preview(to: fav.coordinate, name: fav.label, address: fav.address, completion: completion)
            }
            return item
        }

        // Fahrzeit zu Zuhause und Arbeit nachreichen, sobald sie berechnet ist
        for (item, fav) in zip(favoriteItems, [favorites.home, favorites.work].compactMap { $0 } + favorites.others)
        where fav.kind != .other {
            Task { @MainActor in
                guard let seconds = await model.navigation.driveTime(to: fav.coordinate) else { return }
                item.setDetailText("\(Format.minutes(seconds: seconds)) · \(fav.address ?? fav.label)")
            }
        }

        let recentItems: [CPListItem] = model.recents.items
            .filter { r in !favorites.items.contains { $0.coordinate.distance(to: r.coordinate) < 50 } }
            .prefix(5).map { recent in
                let item = CPListItem(text: recent.name, detailText: recent.address,
                                      image: UIImage(systemName: "clock.fill",
                                                     withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .semibold)))
                item.handler = { [weak self] _, completion in
                    self?.preview(to: recent.coordinate, name: recent.name, address: recent.address, completion: completion)
                }
                return item
            }

        var sections: [CPListSection] = []
        if !favoriteItems.isEmpty { sections.append(CPListSection(items: favoriteItems, header: String(localized: "Favoriten"), sectionIndexTitle: nil)) }
        if !recentItems.isEmpty { sections.append(CPListSection(items: recentItems, header: String(localized: "Zuletzt"), sectionIndexTitle: nil)) }
        if !inviteItems.isEmpty { sections.append(CPListSection(items: inviteItems, header: String(localized: "Einladungen"), sectionIndexTitle: nil)) }
        if !meetupItems.isEmpty { sections.append(CPListSection(items: meetupItems, header: String(localized: "Treffpunkte"), sectionIndexTitle: nil)) }
        sections.append(CPListSection(items: friendItems.isEmpty
            ? [CPListItem(text: String(localized: "Gerade ist niemand unterwegs"), detailText: nil)]
            : friendItems,
            header: String(localized: "Freunde"), sectionIndexTitle: nil))
        return CPListTemplate(title: String(localized: "Ziele"), sections: sections)
    }

    private func preview(to coordinate: CLLocationCoordinate2D, name: String, address: String? = nil,
                         hours: [[Range<Int>]]? = nil, fromMap: Bool = false, completion: @escaping () -> Void) {
        let waypoint = Waypoint(coordinate: coordinate, name: name)
        activeSuggestion = nil
        // Jede neue Auswahl macht eine noch laufende Planung ungültig (harter Abbruch)
        previewGeneration &+= 1
        previewTask?.cancel()
        let generation = previewGeneration
        // Von wo aus gewählt wurde: Ist diese Ansicht weg (Zurück/Verlassen), wird die Planung verworfen
        let origin: CPTemplate? = fromMap ? manager.interfaceController?.rootTemplate : manager.interfaceController?.topTemplate
        pendingDestination = Place(id: UUID().uuidString, name: name, address: address, coordinate: coordinate, hours: hours)
        lastMapInteraction = Date()   // Startausschnitt nicht mehr nachrahmen, während die Route lädt
        // Ortsangaben für die Vorschau (Öffnungszeiten, Telefon) parallel zur Route holen – die Vorschau zeigt sie
        // unter dem Namen und bietet „Anrufen“ (statt einer eigenen Ortskarte vorher, 22.11.)
        previewPhone = nil
        previewDetails = nil
        previewStatus = hours.map { OsmPlaces.status($0) }
        let placeForDetails = pendingDestination!
        let detailsTask = Task { @MainActor in await Self.placeDetails(placeForDetails, eventTitle: Self.eventTitle(near: coordinate)) }
        // Eigene Routenoptionen: Deutsch (sonst gilt die Systemsprache des iPhones, z. B. Englisch) und Auto
        // Mapbox meldet den Abschluss aus einem Hintergrund-Task; CarPlay bekommt ihn auf dem Hauptthread
        let completion = { DispatchQueue.main.async(execute: completion) }
        guard let here = AppModel.shared.location.lastLocation else {
            manager.previewRoutes(to: waypoint, completionHandler: completion)
            return
        }
        let options = NavigationRouteOptions(
            waypoints: [Waypoint(location: here, name: String(localized: "Aktueller Standort")), waypoint],
            profileIdentifier: .automobileAvoidingTraffic,
            locale: Locale.navigation,
            distanceUnit: .kilometer)
        RoutePreferences.apply(to: options)
        // Selbst berechnen, um bis zu drei Routen anzubieten (schnellste, kürzeste, ohne Autobahn).
        // Scheitert die Berechnung, übernimmt Mapbox wie bisher (mit seiner Fehlermeldung).
        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let provider = navigationProvider.mapboxNavigation.routingProvider()
            // Hinterhof: zur Zufahrt an der Straße der Adresse, nicht zur nächstgelegenen Straße (23.12.)
            if let access = await Entrances.access(for: coordinate, address: address) {
                options.waypoints[options.waypoints.count - 1] = Waypoint(coordinate: access, name: name)
            }
            guard let routes = try? await provider.calculateRoutes(options: options).value else {
                guard self.previewStillWanted(generation, origin: origin, fromMap: fromMap) else { completion(); return }
                self.manager.previewRoutes(for: options, completionHandler: completion)
                return
            }
            let wide = await RouteVariety.widen(routes, options: options, using: provider)
            await self.takeDetails(detailsTask)
            guard self.previewStillWanted(generation, origin: origin, fromMap: fromMap) else { completion(); return }
            await self.manager.previewRoutes(for: wide)
            completion()
        }
    }

    /// Öffnungszeiten und Telefon zum Ziel. Bei Terminen ist der Ort oft nur eine Adresse („Friedrichstraße 2“) –
    /// dann zuerst nach dem Termintitel dort suchen („Reformer Balance“), das ist meist das Geschäft (22.11.).
    private static func placeDetails(_ place: Place, eventTitle: String?) async -> (status: String?, phone: String?, details: SearchService.Details?) {
        async let apple = ApplePlaces.mapItem(for: place)
        var d: SearchService.Details?
        if let eventTitle { d = await SearchService.details(name: eventTitle, at: place.coordinate) }
        if d?.hours == nil && d?.hoursText == nil && d?.phone == nil { d = await SearchService.details(name: place.name, at: place.coordinate) ?? d }
        let applePhone = eventTitle == nil ? (await apple)?.phoneNumber : nil   // Apple kennt bei einer reinen Adresse kein Geschäft
        let phone = applePhone.flatMap { $0.isEmpty ? nil : $0 } ?? d?.phone
        return ((d?.hours ?? place.hours).map { OsmPlaces.status($0) } ?? d?.hoursText, phone, d)
    }

    /// Titel des vorgeschlagenen Termins, wenn das Ziel dessen Ort ist
    static func eventTitle(near coordinate: CLLocationCoordinate2D) -> String? {
        guard let s = RouteSuggestions.shared.current, case .calendar(let title, _) = s.reason, !title.isEmpty,
              s.place.coordinate.distance(to: coordinate) < 150 else { return nil }
        return title
    }

    /// Ortsangaben übernehmen – höchstens 1,5 s auf sie warten, die Route geht vor. Was später kommt, wird in das
    /// offene Vorschaufenster nachgetragen. (Vorher wartete eine TaskGroup trotz „Abbruch“ auf die Ortsangaben –
    /// OpenStreetMap brauchte bis zu 30 s, so lange erschien keine Vorschau; Log 22.11.)
    private func takeDetails(_ task: Task<(status: String?, phone: String?, details: SearchService.Details?), Never>) async {
        let generation = previewGeneration
        let info: (status: String?, phone: String?, details: SearchService.Details?)? = await withCheckedContinuation { cont in
            let once = Once()
            Task { @MainActor in
                let value = await task.value
                if !once.done { once.done = true; cont.resume(returning: value); return }
                // Zu spät für den Aufbau der Vorschau: nachtragen, wenn sie noch dieselbe ist
                guard generation == self.previewGeneration else { return }
                self.apply(value)
                if #available(iOS 27, *), self.previewPanelShown, let choice = self.previewChoice { self.showPreviewPanel(selected: choice) }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1500))
                if !once.done { once.done = true; cont.resume(returning: nil) }
            }
        }
        if let info { apply(info) }
    }

    @MainActor private final class Once { var done = false }

    private func apply(_ info: (status: String?, phone: String?, details: SearchService.Details?)) {
        previewStatus = info.status ?? previewStatus
        previewPhone = info.phone
        previewDetails = info.details
    }

    private var previewGeneration = 0
    /// Öffnungsstatus und Telefon des Vorschau-Ziels (aus Mapbox/OSM, Telefon von Apple)
    private var previewStatus: String?
    private var previewPhone: String?
    private var previewDetails: SearchService.Details?
    /// iOS 27: eigenes Vorschaufenster (CPMapPanel) ist offen
    private var previewPanelShown = false
    private var previewChoice: CPRouteChoice?
    private var previewTask: Task<Void, Never>?

    /// Darf die berechnete Vorschau noch erscheinen? Nicht, wenn inzwischen ein anderes Ziel gewählt wurde, eine
    /// Navigation läuft oder die Ansicht, aus der gewählt wurde, verlassen ist (Liste geschlossen, auf der Karte etwas
    /// anderes geöffnet). Vorher öffnete sich die Vorschau trotzdem – auch über einer schon laufenden Fahrt.
    private func previewStillWanted(_ generation: Int, origin: CPTemplate?, fromMap: Bool) -> Bool {
        let interface = manager.interfaceController
        var reason: String?
        if Task.isCancelled || generation != previewGeneration { reason = "anderes Ziel gewählt" }
        else if AppModel.shared.navigation.isNavigating || manager.carPlayNavigationViewController != nil { reason = "Navigation läuft" }
        else if let origin, !(interface?.templates.contains { $0 === origin } ?? false) { reason = "Ansicht verlassen" }
        else if fromMap, let top = interface?.topTemplate, top !== origin { reason = "auf der Karte etwas anderes geöffnet" }
        guard let reason else { return true }
        Diag.log("Routenplanung abgebrochen (\(reason)) – keine Vorschau")
        if generation == previewGeneration { hideLoading(); pendingDestination = nil }
        autoStart = false          // sonst startete danach die vorige Vorschau
        guidanceStarting = nil
        return false
    }

    private var pendingDestination: Place?
    /// Gerade gezeigte Vorschau ist ein Routenvorschlag (Zurück = ablehnen)
    private var activeSuggestion: RouteSuggestions.Suggestion? {
        didSet {
            // Infofenster rechts oben, neben CarPlays Auswahlkarte (die verdeckt die linke Seite)
            SuggestionCardView.place(&suggestionCard, suggestion: activeSuggestion,
                                     in: manager.carPlayMapViewController?.view, rightAligned: true)
        }
    }
    private var suggestionCard: SuggestionCardView?
    /// Je Fahrt jeden Vorschlag höchstens einmal von selbst als Vorschau öffnen (nicht nach dem Wegklicken wieder)
    private var presentedSuggestions: Set<String> = []

    /// Routenvorschlag wie bei Apple Karten: kurz nach dem Verbinden (ohne laufende Navigation) gleich die Vorschau
    /// der vorgeschlagenen Route mit „Starten“ – eine Route, keine Auswahl. „Zurück“ lehnt ab (auch im Dashboard weg).
    func offerRouteSuggestion() {
        Task { @MainActor [weak self] in
            // Standort und Sitzung brauchen nach dem Verbinden einen Moment
            try? await Task.sleep(for: .seconds(4))
            guard let self, self.isConnected, !AppModel.shared.navigation.isNavigating,
                  let suggestion = await RouteSuggestions.shared.refresh(force: true),
                  let routes = RouteSuggestions.shared.currentRoutes else { return }
            await self.presentSuggestion(suggestion, routes: routes)
        }
    }

    /// Kann die große Karte gerade eine Vorschlags-Vorschau zeigen? (verbunden, keine Navigation, nichts anderes offen)
    private var canPresentSuggestion: Bool {
        isConnected && !AppModel.shared.navigation.isNavigating && activeSuggestion == nil
            && (manager.currentActivity == .browsing || manager.currentActivity == nil)
            && manager.interfaceController?.templates.count ?? 0 <= 1
    }

    private func presentSuggestion(_ suggestion: RouteSuggestions.Suggestion, routes: NavigationRoutes) async {
        guard canPresentSuggestion else {
            Diag.log("Routenvorschlag nicht in der großen Karte (Navigation, Vorschau oder Liste offen): \(suggestion.title)")
            return
        }
        activeSuggestion = suggestion
        presentedSuggestions.insert(suggestion.place.id)
        pendingDestination = suggestion.place
        // Auch hier Öffnungszeiten und Telefon in die Vorschau (vorher nur bei selbst gewählten Zielen)
        previewStatus = suggestion.place.hours.map { OsmPlaces.status($0) }
        previewPhone = nil
        previewDetails = nil
        let place = suggestion.place
        await takeDetails(Task { await Self.placeDetails(place, eventTitle: Self.eventTitle(near: place.coordinate)) })
        await manager.previewRoutes(for: routes)
        Diag.log("Routenvorschlag als Vorschau gezeigt: \(suggestion.title)")
    }

    /// Zurück auf der großen Karte: Ist ein Vorschlag noch offen (weder angenommen noch abgelehnt), seine Vorschau aber
    /// weg, wieder zeigen. 22.12.: Mitfahrer-Frage im Dashboard beantwortet, danach war die Vorschau in der großen Karte
    /// verschwunden, der Vorschlag stand aber weiter im Dashboard – ablehnen ging nicht mehr.
    func resumeSuggestionIfHidden() {
        guard isConnected, let current = RouteSuggestions.shared.current, let routes = RouteSuggestions.shared.currentRoutes,
              manager.currentActivity != .previewing else { return }
        activeSuggestion = nil   // Vorschau ist ohne Ablehnen verschwunden
        guard canPresentSuggestion else { return }
        Diag.log("Routenvorschlag wieder gezeigt (Vorschau war ohne Ablehnen weg): \(current.title)")
        Task { await presentSuggestion(current, routes: routes) }
    }

    /// Vorschlag neu berechnet (man fährt ohne Navigation los) oder erledigt (angekommen): eine offene Vorschau des
    /// Vorschlags nachziehen bzw. schließen. Vorher blieb sie mit Startpunkt und Ankunftszeit vom Losfahren stehen.
    func suggestionUpdated() {
        // Vorschlag kam erst nach dem Verbinden (oder der erste Versuch fand keinen): jetzt in der großen Karte zeigen.
        // Vorher nur einmal 4 s nach dem Verbinden – kam er später, stand er nur im Dashboard und ließ sich nicht
        // ablehnen (10.12.)
        if activeSuggestion == nil, let current = RouteSuggestions.shared.current,
           !presentedSuggestions.contains(current.place.id),
           let routes = RouteSuggestions.shared.currentRoutes, canPresentSuggestion {
            Task { await presentSuggestion(current, routes: routes) }
            return
        }
        guard let shown = activeSuggestion, manager.currentActivity == .previewing else { return }
        let suggestions = RouteSuggestions.shared
        if let current = suggestions.current, current.place.id == shown.place.id, let routes = suggestions.currentRoutes {
            activeSuggestion = current
            Task { await manager.previewRoutes(for: routes) }   // Mapbox ersetzt die offene Vorschau
        } else {
            activeSuggestion = nil   // sonst lehnt das Schließen einen neuen Vorschlag gleich mit ab
            Diag.log("Vorschau des Vorschlags geschlossen: \(shown.title) erledigt")
            Task { await manager.cancelRoutesPreview() }
        }
    }

    /// Ziel aus einer Liste gewählt: sofort zur Karte, Kamera zeigt Start und Ziel, am Ziel dreht ein Ladekreis.
    /// Sobald die Route da ist, öffnet Mapbox die Vorschau und rahmt die Route ein.
    /// (Vorher passierte bei schlechtem Netz sichtbar nichts – es wirkte eingefroren.)
    func select(_ place: Place, done: @escaping () -> Void) {
        if AppModel.shared.navigation.isNavigating {
            Task { @MainActor in
                await AppModel.shared.navigation.addStop(place)   // läuft schon eine Fahrt: Zwischenstopp
                CarPlayUI.shared.popToRoot(animated: true)
                done()
            }
            return
        }
        startPreview(place)
        done()
    }

    private func startPreview(_ place: Place) {
        CarPlayUI.shared.popToRoot(animated: true)
        showLoading(at: place)
        preview(to: place.coordinate, name: place.name, address: place.address, hours: place.hours, fromMap: true) { [weak self] in
            MainActor.assumeIsolated { self?.hideLoading() }
        }
    }

    /// Schalter in den Einstellungen: Ortskarte vor der Route (Test, ob CarPlay die Vorlage Navigations-Apps erlaubt)
    // MARK: Ladephase bis zur Routenvorschau

    private var loadingView: RouteLoadingView?
    private var loadingTarget: CLLocationCoordinate2D?
    private var loadingTimer: Timer?

    private func showLoading(at place: Place) {
        hideLoading()
        guard let host = manager.carPlayMapViewController?.view, let map = browseMap else { return }
        // Kamera: eigener Standort und Ziel zusammen im Bild
        if let me = AppModel.shared.location.lastLocation?.coordinate,
           let camera = try? map.mapView.mapboxMap.camera(
               for: [me, place.coordinate],
               camera: CameraOptions(bearing: 0, pitch: 0),
               coordinatesPadding: UIEdgeInsets(top: 90, left: 90, bottom: 90, right: 90),
               maxZoom: 16,
               offset: nil) {
            map.navigationCamera.stop()
            map.mapView.camera.ease(to: camera, duration: 0.6)
        }
        let view = RouteLoadingView(title: place.name)
        host.addSubview(view)
        loadingView = view
        loadingTarget = place.coordinate
        positionLoading()
        // Mitführen, während die Kamera schwenkt; nach 30 s ohne Antwort aufgeben
        var ticks = 0
        loadingTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                ticks += 1
                if ticks > 600 { self.hideLoading(); return }
                self.positionLoading()
            }
        }
    }

    private func positionLoading() {
        guard let view = loadingView, let target = loadingTarget, let host = view.superview else { return }
        var point: CGPoint?
        if let mirror = flyover, mirror.mapView.window != nil {
            point = mirror.mapView.convert(target, toPointTo: host)
        } else if let map = browseMap {
            point = map.convert(map.mapView.mapboxMap.point(for: target), to: host)
        }
        guard let p = point, p.x.isFinite, p.y.isFinite else { return }
        view.center = CGPoint(x: p.x, y: p.y - view.bounds.height / 2 + 14)
    }

    private func hideLoading() {
        loadingTimer?.invalidate()
        loadingTimer = nil
        loadingView?.removeFromSuperview()
        loadingView = nil
        loadingTarget = nil
    }

    // MARK: Direkt losfahren (Schnellwahl im Dashboard)

    private var autoStart = false
    private var previewTrip: CPTrip?
    /// Die einzeln gezeigten Routen der aktuellen Vorschau (Pfeile zum Blättern)
    private var splitTrips: [CPTrip] = []

    /// Wartende Fahrt aus dem Dashboard (Freund oder Favorit angetippt)
    private var dashboardRequest: (place: Place, preview: Bool)?
    /// Läuft gerade ein Start? Mehrfaches Tippen startete mehrere Berechnungen parallel – die App stürzte ab.
    private var guidanceStarting: Date?

    /// Dashboard-Knopf: sofort die große Meeterz-Ansicht öffnen (mit Ladeanzeige), dann die Fahrt starten
    /// `preview`: Routenvorschlag – die große Karte öffnet die Routenauswahl statt gleich zu starten
    func openFromDashboard(_ place: Place, scene: UIScene?, preview: Bool = false) {
        guard isConnected else { return }
        if !preview, let started = guidanceStarting, Date().timeIntervalSince(started) < 20 { return }
        if !preview { guidanceStarting = Date() }
        dashboardRequest = (place, preview)
        Diag.log("Dashboard: \(place.name) angetippt – öffne Meeterz")
        if let scene, let url = URL(string: "meeterz://carplay/route") {
            scene.open(url, options: nil) { [weak self] ok in
                Task { @MainActor in
                    if !ok { Diag.log("Dashboard: Meeterz ließ sich nicht öffnen – starte trotzdem") }
                    self?.consumeDashboardRequest()
                }
            }
        } else {
            consumeDashboardRequest()
        }
        // Falls die Rückmeldung ausbleibt, trotzdem starten
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.consumeDashboardRequest()
        }
    }

    func consumeDashboardRequest() {
        guard let request = dashboardRequest else { return }
        dashboardRequest = nil
        if request.preview { previewSuggestion(request.place) } else { startGuidance(to: request.place, showProgress: true) }
    }

    /// Routenvorschlag aus dem Dashboard: Routenauswahl auf der großen Karte. „Zurück“ ohne Start verwirft den
    /// Vorschlag für diese Fahrt (carPlayManagerDidCancelPreview).
    private func previewSuggestion(_ place: Place) {
        guard !AppModel.shared.navigation.isNavigating else { go(to: place); return }
        Diag.log("Dashboard: Routenvorschlag \(place.name) – Routenauswahl")
        select(place) {}
        // nach select (das setzt eine neue Auswahl zurück): Vorschlag merken, damit „Zurück“ ihn verwirft
        activeSuggestion = RouteSuggestions.shared.current.flatMap { $0.place.id == place.id ? $0 : nil }
    }

    /// Route berechnen und sofort starten, ohne Vorschau
    func startGuidance(to place: Place, showProgress: Bool = false) {
        guard isConnected else { return }
        if AppModel.shared.navigation.isNavigating { guidanceStarting = nil; go(to: place); return }
        guidanceStarting = guidanceStarting ?? Date()
        autoStart = true
        if showProgress {
            CarPlayUI.shared.popToRoot(animated: false)
            showLoading(at: place)
        }
        preview(to: place.coordinate, name: place.name, address: place.address, fromMap: true) { [weak self] in
            MainActor.assumeIsolated {
                self?.hideLoading()
                self?.startPendingTrip()
                self?.guidanceStarting = nil
            }
        }
    }

    private func startPendingTrip() {
        guard autoStart else { return }
        autoStart = false
        guard let trip = previewTrip, let choice = trip.routeChoices.first,
              let template = manager.interfaceController?.topTemplate as? CPMapTemplate else { return }
        pauseAlerts()   // Mapbox tauscht gleich die Ansicht
        if #available(iOS 27, *) { hidePreviewPanel() }
        manager.mapTemplate(template, startedTrip: trip, using: choice)
    }

    // MARK: Sprachansagen (Alle / Nur Warnungen / Aus)

    private func voiceButton() -> CPBarButton {
        let mode = MeeterzSpeechSynthesizer.shared.mode
        let image = UIImage(systemName: mode.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold))
            ?? UIImage()
        // Wie Apple Karten/Waze: Tippen zeigt Alle Ansagen / Nur Warnungen / Aus zur Wahl – an Stelle der Kartenknöpfe,
        // weil CarPlay in der oberen Leiste nur zwei Knöpfe erlaubt
        return CPBarButton(image: image) { [weak self] _ in self?.showVoicePicker(!(self?.voicePickerOpen ?? true)) }
    }

    private var voicePickerOpen = false
    private var voicePickerClose: DispatchWorkItem?

    private func showVoicePicker(_ open: Bool) {
        voicePickerClose?.cancel()
        voicePickerOpen = open
        refreshFollowButton(force: true)
        guard open else { return }
        let close = DispatchWorkItem { [weak self] in self?.showVoicePicker(false) }
        voicePickerClose = close
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: close)
    }

    private func voiceOptionButtons() -> [CPMapButton] {
        let current = MeeterzSpeechSynthesizer.shared.mode
        return MeeterzSpeechSynthesizer.VoiceMode.allCases.map { mode in
            let button = CPMapButton { [weak self] _ in
                MeeterzSpeechSynthesizer.shared.mode = mode
                self?.showVoicePicker(false)
                self?.refreshVoiceButton()
            }
            let symbol = UIImage(systemName: mode.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold))
            button.image = mode == current ? symbol.map(Self.selectedDisc) : symbol
            return button
        }
    }

    /// Gewählte Option: gefüllter Kreis mit ausgespartem Symbol – sichtbar, egal ob CarPlay das Bild einfärbt
    private static func selectedDisc(_ symbol: UIImage) -> UIImage {
        let side = max(symbol.size.width, symbol.size.height) + 14
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
            UIColor.white.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: side, height: side))
            symbol.withRenderingMode(.alwaysOriginal)
                .draw(in: CGRect(x: (side - symbol.size.width) / 2, y: (side - symbol.size.height) / 2,
                                 width: symbol.size.width, height: symbol.size.height),
                      blendMode: .destinationOut, alpha: 1)
        }.withRenderingMode(.alwaysTemplate)
    }

    /// Ausrichtung direkt umschalten wie in Apple Karten: Fahrtrichtung oben ↔ Norden oben. Sitzt in der oberen Leiste,
    /// weil CarPlay nur vier Kartenknöpfe erlaubt und die belegt sind (vorher nur im Menü – 23.11.).
    private func orientationButton() -> CPBarButton {
        let image = UIImage(systemName: MapPreferences.northUp ? "location.fill" : "location.north.line.fill",
                            withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)) ?? UIImage()
        return CPBarButton(image: image) { _ in MapPreferences.setNorthUp(!MapPreferences.northUp) }   // setzt die Knöpfe neu
    }

    private func browsingLeadingButtons() -> [CPBarButton] { [orientationButton()] }

    /// Knöpfe nach einem Wechsel (auch vom iPhone aus) neu setzen – CarPlay-Knöpfe lassen sich nicht ändern
    func refreshVoiceButton() {
        guard isConnected, let template = manager.interfaceController?.rootTemplate as? CPMapTemplate else { return }
        switch manager.currentActivity {
        case .navigating: template.leadingNavigationBarButtons = [voiceButton(), orientationButton()]
        case .browsing: template.leadingNavigationBarButtons = browsingLeadingButtons()
        default: break
        }
    }

    // MARK: Stehende Karte erkennen (nur Protokoll)

    /// „Die große Karte bleibt komplett stehen“ ist kein Hänger des Hauptthreads (den meldet der StallLogger) –
    /// die App läuft weiter, nur die Kamera der sichtbaren Karte bewegt sich nicht. Darum hier gesondert: fährt das
    /// Auto (> 15 km/h), die Kamera steht aber seit 15 s still, einmal festhalten, welcher Zustand vorliegt.
    private var freezeWatch: Timer?
    private var frozenSince: Date?
    private var lastCameraKey = ""
    private var freezeLogged = false

    private func startFreezeWatch() {
        freezeWatch?.invalidate()
        freezeWatch = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkFreeze() }
        }
    }

    private func checkFreeze() {
        guard let loc = AppModel.shared.location.lastLocation, loc.speed > 4,
              Date().timeIntervalSince(loc.timestamp) < 10,
              let map = displayedMap, let cam = map.mapView.mapboxMap?.cameraState,
              // Nur zählen, solange die große Karte wirklich vorn ist: Liegt das Dashboard oder eine andere App vorn,
              // zeichnet Mapbox (zu Recht) nicht weiter – das meldete am 28.10. viele falsche „Karte steht“.
              map.window?.windowScene?.activationState == .foregroundActive else {
            frozenSince = nil; freezeLogged = false; return
        }
        let key = String(format: "%.5f,%.5f,%.1f", cam.center.latitude, cam.center.longitude, cam.bearing)
        // Auch eine Flyover-Karte ohne neue Bilder zählt als stehend, selbst wenn Mapbox darunter weiterläuft
        let flyoverStale = (flyover?.frameAge ?? 0) > 5
        if key != lastCameraKey && !flyoverStale {
            lastCameraKey = key
            if freezeLogged { Diag.log("CarPlay: Karte bewegt sich wieder") }
            frozenSince = nil; freezeLogged = false
            return
        }
        let since = frozenSince ?? Date()
        frozenSince = since
        guard !freezeLogged, Date().timeIntervalSince(since) > 15 else { return }
        freezeLogged = true
        let isNav = map === navMap
        let camState = map.navigationCamera.currentCameraState
        Diag.log("CarPlay: Karte steht seit \(Int(Date().timeIntervalSince(since))) s bei \(Int(loc.speed * 3.6)) km/h – sichtbar: \(isNav ? "Navigation" : "Browse"), Aktivität: \(String(describing: manager.currentActivity)), Kamera: \(camState), Navigation läuft (App): \(AppModel.shared.navigation.isNavigating), Flyover: \(flyover?.diagnostics ?? "aus")")
    }

    // MARK: Kartenstil sofort wechseln (Einstellung „Karte in CarPlay“)

    func applyMapStyle() {
        guard isConnected else { return }
        let satellite = CarPlayFlyoverMirror.satellite
        manager.styles = NavigationStyles.carPlay()
        for map in [browseMap, navMap].compactMap({ $0 }) {
            Satellite3DBuildings.install(on: map.mapView, satellite: satellite)
            TrafficLayer.install(on: map.mapView)
        }
        // Die Karte, die gerade wirklich im Fenster ist. Vorher entschied `currentActivity`: meldete CarPlay während der
        // Fahrt etwas anderes als `.navigating`, hängte sich Flyover an die verdeckte Browse-Karte (ohne Fenster) –
        // und blieb unsichtbar, bis zufällig ein anderer Weg neu einhängte (Fahrt am 27.10.: 7 Minuten).
        let current = displayedMap
        if CarPlayFlyoverMirror.isEnabled {
            let mirror = flyover ?? CarPlayFlyoverMirror(friendsVisible: { [weak self] in self?.friendsShown ?? true },
                                                       currentMap: { [weak self] in self?.displayedMap })
            flyover = mirror
            if let current { mirror.attach(to: current) }
        } else {
            flyover?.detach()
            flyover = nil
        }
        CarPlayDashboard.shared.applyMapType()
        CarPlayDashboard.cluster.applyMapType()
        Diag.log("CarPlay: Kartenstil gewechselt (Flyover=\(CarPlayFlyoverMirror.isEnabled), Satellit=\(satellite)), \(DriveHealth.memory)")
    }

    // MARK: Einladungen empfangen

    /// Neue Einladungen als Hinweis mit Annehmen/Ablehnen anzeigen
    private func watchInvites() {
        guard isConnected else { return }
        withObservationTracking {
            _ = AppModel.shared.meetups.incomingPending
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isConnected else { return }
                self.presentNewInvites()
                self.watchInvites()
            }
        }
        presentNewInvites()
    }

    private func presentNewInvites() {
        guard let controller = manager.interfaceController, controller.presentedTemplate == nil else { return }
        guard let meetup = AppModel.shared.meetups.incomingPending.first(where: { !shownInvites.contains($0.id) }) else { return }
        shownInvites.insert(meetup.id)
        presentInvite(meetup)
    }

    private func presentInvite(_ meetup: Meetup) {
        guard let controller = manager.interfaceController else { return }
        let alert = CPAlertTemplate(
            titleVariants: [String(localized: "\(meetup.otherName) lädt dich ein: \(meetup.placeName)"), String(localized: "\(meetup.otherName) lädt dich ein")],
            actions: [
                CPAlertAction(title: String(localized: "Annehmen"), style: .default) { [weak self] _ in
                    CarPlayUI.shared.dismiss(animated: true)
                    Task { @MainActor in
                        await AppModel.shared.meetups.respond(meetup, accept: true)
                        self?.go(to: meetup.place)
                    }
                },
                CPAlertAction(title: String(localized: "Ablehnen"), style: .cancel) { [weak self] _ in
                    CarPlayUI.shared.dismiss(animated: true)
                    Task { @MainActor in await AppModel.shared.meetups.respond(meetup, accept: false) }
                },
            ]
        )
        CarPlayUI.shared.present(alert, animated: true)
    }

    /// Läuft schon eine Navigation, wird der Ort Zwischenstopp, sonst Routenvorschau
    func go(to place: Place) {
        if AppModel.shared.navigation.isNavigating {
            Task { await AppModel.shared.navigation.addStop(place) }
        } else {
            preview(to: place.coordinate, name: place.name, address: place.address) {}
        }
    }

    var inviteDestination: Place? {
        AppModel.shared.navigation.destination ?? pendingDestination
    }

    /// Gefahr melden (wie iPhone HazardReportSheet): Art wählen, dann zurück zur Karte
    private func showHazardReport() {
        let items: [CPListItem] = HazardStore.Kind.allCases.map { kind in
            let item = CPListItem(text: kind.title, detailText: nil, image: UIImage(systemName: kind.symbol))
            item.handler = { _, done in
                CarPlayUI.shared.popToRoot(animated: true)
                Task { await HazardStore.shared.report(kind) }
                done()
            }
            return item
        }
        CarPlayUI.shared.push(CPListTemplate(title: String(localized: "Gefahr melden"), sections: [CPListSection(items: items)]), animated: true)
    }

    /// Während der Fahrt: Stopp hinzufügen und Freunde zum Fahrtziel einladen
    private func showInviteList() {
        let model = AppModel.shared
        guard let place = inviteDestination else { return }
        let friends = model.friends.accepted

        let stop = CPListItem(text: String(localized: "Stopp hinzufügen"), detailText: nil,
                              image: UIImage(systemName: "plus.circle.fill"))
        stop.handler = { [weak self] _, done in
            CarPlayUI.shared.pop(animated: false)
            self?.showSearchHub()
            done()
        }
        var sections: [CPListSection] = []
        // Kurz Bescheid geben: an alle, die ich hier treffe, die schon dort sind oder auch hierher fahren –
        // sonst erst den Freund wählen
        let partners = meetupPartners(at: place)
        if !friends.isEmpty {
            let names = partners.ids.compactMap { model.friend($0)?.displayName.split(separator: " ").first.map(String.init) }
            let tell = CPListItem(text: String(localized: "Kurz Bescheid geben"),
                                  detailText: names.isEmpty ? String(localized: "Freund wählen") : String(localized: "an ") + names.joined(separator: ", "),
                                  image: UIImage(systemName: "text.bubble.fill"))
            tell.handler = { [weak self] _, done in
                if partners.ids.isEmpty { self?.showMessageRecipients() }
                else { self?.showQuickReplies(to: partners.ids, meetupId: partners.meetupId, replace: true) }
                done()
            }
            sections.append(CPListSection(items: [tell]))
        }
        if let convoy = convoySection() { sections.append(convoy) }
        if let charge = chargeSection() { sections.append(charge) }
        let hazard = CPListItem(text: String(localized: "Gefahr melden"), detailText: String(localized: "Warnt andere Meeterz-Fahrer"),
                                image: UIImage(systemName: "exclamationmark.triangle.fill"))
        hazard.handler = { [weak self] _, done in self?.showHazardReport(); done() }
        let riders = Passengers.shared.ridingNow.compactMap { AppModel.shared.friend($0)?.firstName }
        let passengers = CPListItem(text: String(localized: "Wer fährt mit?"),
                                    detailText: riders.isEmpty ? String(localized: "Beifahrer zum Konvoi zählen") : riders.joined(separator: ", "),
                                    image: UIImage(systemName: "person.2.fill"))
        passengers.handler = { [weak self] _, done in self?.showPassengerPicker(); done() }
        sections.append(CPListSection(items: [stop, hazard, passengers]))

        var items: [CPListItem] = []
        if friends.count > 1 {
            let all = CPListItem(text: String(localized: "Alle einladen"), detailText: nil)
            all.handler = { [weak self] _, done in
                self?.sendInvites(to: friends.map(\.friendId), place: place)
                CarPlayUI.shared.pop(animated: true)
                done()
            }
            items.append(all)
        }
        for friend in friends.prefix(max(0, CPListTemplate.maximumItemCount - items.count - 6)) {
            let detail = friendArrival(friend.friendId, at: place).map { String(localized: "Kommt auch hierher · an \(ActivityFormat.time($0))") } ?? String(localized: "Einladen")
            let item = CPListItem(text: friend.displayName, detailText: detail)
            item.handler = { [weak self] _, done in
                self?.sendInvites(to: [friend.friendId], place: place)
                CarPlayUI.shared.pop(animated: true)
                done()
            }
            items.append(item)
        }
        if !items.isEmpty { sections.append(CPListSection(items: items, header: String(localized: "Einladen"), sectionIndexTitle: nil)) }
        let template = CPListTemplate(title: place.name, sections: sections)
        CarPlayUI.shared.push(template, animated: true)
    }

    private func sendInvites(to ids: [UUID], place: Place) {
        Task { @MainActor in
            var sent = 0
            for id in ids where await AppModel.shared.meetups.propose(to: id, place: place, silent: true) { sent += 1 }
            showNotice(sent == 0 ? String(localized: "Einladung fehlgeschlagen.")
                                 : sent == 1 ? String(localized: "Einladung gesendet.") : String(localized: "\(sent) Einladungen gesendet."))
        }
    }

    private func showNotice(_ text: String) {
        guard let controller = manager.interfaceController, controller.presentedTemplate == nil else { return }
        let alert = CPAlertTemplate(titleVariants: [text], actions: [
            CPAlertAction(title: "OK", style: .default) { [weak self] _ in
                CarPlayUI.shared.dismiss(animated: true)
            }
        ])
        CarPlayUI.shared.present(alert, animated: true)
    }

    // MARK: Suche (Tastatur im Stand, Diktat beim Fahren – das entscheidet CarPlay selbst)

    func showSearch() {
        Diag.log("CarPlay-Suche geöffnet, vom Auto gesperrt: \(Self.describe(session?.limitedUserInterfaces ?? []))")
        let template = CPSearchTemplate()
        template.delegate = self
        CarPlayUI.shared.push(template, animated: true)
    }
}

extension CarPlayController: CPSearchTemplateDelegate {
    nonisolated func searchTemplate(
        _ searchTemplate: CPSearchTemplate,
        updatedSearchText searchText: String,
        completionHandler: @escaping ([CPListItem]) -> Void
    ) {
        MainActor.assumeIsolated {
            Diag.log("CarPlay-Suche: Eingabe \(searchText.count) Zeichen")
            searchCompletion?([])
            searchTask?.cancel()
            searchCompletion = completionHandler
            let query = searchText.trimmingCharacters(in: .whitespaces)
            guard query.count >= 3 else {
                completionHandler([])
                searchCompletion = nil
                return
            }
            searchTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))   // Tippen bzw. Diktat abwarten
                guard !Task.isCancelled else { return }
                let near = AppModel.shared.location.lastLocation?.coordinate
                let found = (try? await SearchService.search(query, near: near)) ?? []
                // Öffnungszeiten der Treffer (eine Abfrage, höchstens 4 s)
                let places = await OsmPlaces.withHours(Array(found.prefix(CPListTemplate.maximumItemCount)))
                guard !Task.isCancelled, let self else { return }
                let items: [CPListItem] = places.map { place in
                    let detail = [place.hours.map { OsmPlaces.status($0) }, place.address].compactMap { $0 }.joined(separator: " · ")
                    let item = CPListItem(text: place.name, detailText: detail)
                    item.userInfo = place
                    return item
                }
                self.searchCompletion?(items)
                self.searchCompletion = nil
            }
        }
    }

    nonisolated func searchTemplate(
        _ searchTemplate: CPSearchTemplate,
        selectedResult item: CPListItem,
        completionHandler: @escaping () -> Void
    ) {
        MainActor.assumeIsolated {
            guard let place = item.userInfo as? Place else { completionHandler(); return }
            select(place, done: completionHandler)
        }
    }
}

extension CarPlayController: CarPlayManagerDelegate {
    nonisolated func carPlayManager(_ carPlayManager: CarPlayManager, didBeginPanGesture template: CPMapTemplate) {
        MainActor.assumeIsolated { userPanning = true; lastMapInteraction = Date() }
    }

    nonisolated func carPlayManager(_ carPlayManager: CarPlayManager, didEndPanGesture template: CPMapTemplate) {
        MainActor.assumeIsolated { userPanning = false; lastMapInteraction = Date() }
    }

    /// Mapbox legt für die Routenvorschau eine eigene Vorlage an (CarPlay-Standard: Leiste blendet nach Tippen aus)
    nonisolated func carPlayManager(_ carPlayManager: CarPlayManager, templateWillAppear template: CPTemplate, animated: Bool) {
        MainActor.assumeIsolated { if let map = template as? CPMapTemplate { Self.autoHide(map) } }
    }

    nonisolated func carPlayManager(_ carPlayManager: CarPlayManager, willPreview trip: CPTrip) -> CPTrip {
        MainActor.assumeIsolated {
            var shown = Self.withRouteOptions(Self.withBatteryForecast(Self.withPhoneLabels(trip, destination: pendingDestination, status: previewStatus, phone: previewPhone)))
            if let suggestion = activeSuggestion { shown = Self.withSuggestionLabel(shown, suggestion, status: previewStatus, phone: previewPhone) }
            previewTrip = shown
            return shown
        }
    }

    /// Routenauswahl wie auf dem iPhone. Die Karte für die gewählte Route zeigt CarPlay selbst mit Ankunft, Dauer und
    /// Strecke – darum dort nur noch „Schnellste“ / „Alternative 1“ (und Akku/Optionen), nicht noch einmal Dauer und
    /// Strecke (stand doppelt und wich durch andere Rundung ab: „45 Min · 41,5 km“ über „44 Min. · 41 km“).
    /// In der Liste aller Routen steht die Dauer/Strecke als Titel, damit man sie vergleichen kann.
    /// Unter dem Zielnamen stand außerdem noch einmal der Name („Arbeit“ / „Arbeit“): Das Ziel bekommt seine Adresse.
    private static func withPhoneLabels(_ trip: CPTrip, destination: Place?, status: String?, phone: String?) -> CPTrip {
        let all = trip.routeChoices.compactMap { mainRoute(in: $0.userInfo) }
        let choices = trip.routeChoices.enumerated().map { index, choice -> CPRouteChoice in
            guard let route = mainRoute(in: choice.userInfo) else { return choice }
            let label = all.count == trip.routeChoices.count ? RouteVariety.label(for: index, in: all)
                : (index == 0 ? String(localized: "Schnellste") : String(localized: "Alternative \(index)"))
            let detail = "\(Format.minutes(seconds: route.expectedTravelTime)) · \(ActivityFormat.distance(route.distance))"
            // „Schnellste · Über A 59“ – woran sich die Routen unterscheiden (15.12.); kürzere Variante ohne
            let via = all.count == trip.routeChoices.count ? RouteVariety.via(for: index, in: all) : nil
            let labels = [via.map { "\(label) · \($0)" }, label].compactMap { $0 }
            let copy = CPRouteChoice(summaryVariants: [detail],
                                     additionalInformationVariants: labels,
                                     selectionSummaryVariants: labels)
            copy.userInfo = choice.userInfo
            return copy
        }
        var target = trip.destination
        if let destination, let address = destination.address, !address.isEmpty,
           destination.coordinate.distance(to: trip.destination.placemark.coordinate) < 200 {
            // Mit Öffnungsstatus („Geöffnet bis 23:00“) aus Mapbox/OSM und Telefonnummer – Anrufen-Knopf sitzt oben in der Leiste
            let line = [status ?? destination.hours.map { OsmPlaces.status($0) }, phone, address].compactMap { $0 }.joined(separator: " · ")
            target = MKMapItem(placemark: Self.placemark(trip.destination.placemark.coordinate, address: line))
            target.name = destination.name
        }
        let copy = CPTrip(origin: trip.origin, destination: target, routeChoices: choices)
        copy.userInfo = trip.userInfo
        return copy
    }

    /// Adresse einzeilig als Straße (Termin-Orte kommen oft mehrzeilig: „Straße 2\n47441 Moers“)
    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private static func placemark(_ coordinate: CLLocationCoordinate2D, address: String?) -> MKPlacemark {
        let line = oneLine(address ?? "")
        return line.isEmpty ? MKPlacemark(coordinate: coordinate)
            : MKPlacemark(coordinate: coordinate, addressDictionary: [CNPostalAddressStreetKey: line])
    }

    /// Vorschlag: beim Termin statt „Schnellste“ der Termin („Termin 09:00“), sonst die normale Beschriftung.
    /// Beim Termin steht oben der Termin, darunter einmal die Adresse (wie Apple Karten). Vorher war bei Terminen, deren
    /// Ort nur eine Adresse ist, der Zielname die Adresse – CarPlay zeigte sie dann dreimal (17.11.).
    private static func withSuggestionLabel(_ trip: CPTrip, _ suggestion: RouteSuggestions.Suggestion, status: String?, phone: String?) -> CPTrip {
        let all = trip.routeChoices.compactMap { mainRoute(in: $0.userInfo) }
        let choices = trip.routeChoices.enumerated().map { index, choice -> CPRouteChoice in
            guard case .calendar(_, let start) = suggestion.reason else { return choice }
            // „Termin 11:30 · über A 59“ (statt Kalendername, sonst zu lang); ohne klare Straße „Termin 11:30 · Familienkalender“
            let termin = String(localized: "Termin \(ActivityFormat.time(start))")
            let road = all.count == trip.routeChoices.count ? RouteVariety.road(for: index, in: all) : nil
            let reasons = [road.map { termin + " · " + String(localized: "über \($0)") } ?? suggestion.reasonText, termin].compactMap { $0 }
            let copy = CPRouteChoice(summaryVariants: choice.summaryVariants,
                                     additionalInformationVariants: reasons,
                                     selectionSummaryVariants: reasons)
            copy.userInfo = choice.userInfo
            return copy
        }
        let destination: MKMapItem
        if case .calendar(let title, _) = suggestion.reason, !title.isEmpty {
            // Eine Zeile: Öffnungsstatus · Telefon · Adresse (einmal) – Anrufen-Knopf oben in der Leiste
            let address = Self.oneLine(suggestion.place.address ?? suggestion.place.name)
            let line = [status, phone, address.isEmpty || address == title ? nil : address].compactMap { $0 }.joined(separator: " · ")
            destination = MKMapItem(placemark: Self.placemark(trip.destination.placemark.coordinate, address: line))
            destination.name = title
        } else {
            destination = trip.destination
            destination.name = suggestion.place.name.isEmpty ? suggestion.title : suggestion.place.name
        }
        let copy = CPTrip(origin: trip.origin, destination: destination, routeChoices: choices)
        copy.userInfo = trip.userInfo
        return copy
    }

    /// „ohne Maut“ unter jeder Routen-Option, wenn Routenoptionen aktiv sind
    private static func withRouteOptions(_ trip: CPTrip) -> CPTrip {
        guard let summary = RoutePreferences.summary else { return trip }
        let choices = trip.routeChoices.map { choice -> CPRouteChoice in
            let info = (choice.additionalInformationVariants ?? []).map { "\($0) · \(summary)" }
            let copy = CPRouteChoice(summaryVariants: choice.summaryVariants,
                                     additionalInformationVariants: info.isEmpty ? [summary] : info,
                                     selectionSummaryVariants: choice.selectionSummaryVariants ?? [])
            copy.userInfo = choice.userInfo
            return copy
        }
        let copy = CPTrip(origin: trip.origin, destination: trip.destination, routeChoices: choices)
        copy.userInfo = trip.userInfo
        return copy
    }

    /// Zuletzt berechnete Prognosen je Route (Schlüssel: Länge + Fahrzeit + Akkustand)
    private static var forecastCache: [String: String] = [:]

    /// E-Auto: unter jeder Routen-Option „Ankunft mit 54 %“ bzw. „1 Ladestopp · Ankunft 21 %“.
    /// Mapbox wartet synchron auf diese Antwort, und CarPlay friert so lange ein. Darum wird im Hintergrund
    /// gerechnet und höchstens 0,4 s gewartet. Ist es bis dahin nicht fertig (lange Route, Ladesäulen noch nicht
    /// eingelesen), erscheint die Vorschau ohne Prognose. Das Ergebnis landet im Zwischenspeicher für die nächste Vorschau.
    private static func withBatteryForecast(_ trip: CPTrip) -> CPTrip {
        guard EVSettings.enabled, let vehicle = EVSettings.vehicle else { return trip }
        let settings = EVSettings.plannerSettings
        let start = EVSettings.chargePercent
        let routes = trip.routeChoices.map { mainRoute(in: $0.userInfo) }
        // Höhe/Wetter nur, wenn schon geladen (hier wird nicht gewartet) – sonst im Hintergrund für das nächste Mal
        let conditions = routes.map { r in r.flatMap { RouteConditionsService.shared.cached(for: $0) } }
        for (r, c) in zip(routes, conditions) where c == nil { if let r { RouteConditionsService.shared.prefetch(r) } }
        let keys = zip(routes, conditions).map { r, c in r.map { "\(Int($0.distance))-\(Int($0.expectedTravelTime))-\(Int(start))-\(c != nil)" } }
        let missing = zip(routes, keys).compactMap { r, k -> (Route, String)? in
            guard let r, let k, forecastCache[k] == nil else { return nil }
            return (r, k)
        }
        if !missing.isEmpty {
            let done = DispatchSemaphore(value: 0)
            let box = ForecastBox()
            Task.detached(priority: .userInitiated) {
                var texts: [String: String] = [:]
                for (route, key) in missing {
                    let text: String
                    var settings = settings
                    settings.conditions = RouteConditionsService.shared.cached(for: route)
                    switch ChargePlanner.plan(route: route, vehicle: vehicle, startPercent: start, settings: settings, sites: ChargeSites.all) {
                    case .success(let plan) where plan.direct: text = String(localized: "Ankunft mit \(Int(plan.arrivalPercent.rounded())) %")
                    case .success(let plan): text = (plan.stops.count == 1 ? String(localized: "1 Ladestopp") : String(localized: "\(plan.stops.count) Ladestopps")) + " · " + String(localized: "Ankunft \(Int(plan.arrivalPercent.rounded())) %")
                    case .failure: text = String(localized: "Akku reicht nicht – kein Ladeplan")
                    }
                    texts[key] = text
                }
                box.set(texts)
                done.signal()
                // Kam es zu spät, steht es so bei der nächsten Vorschau bereit
                let result = texts
                await MainActor.run { forecastCache.merge(result) { $1 } }
            }
            if done.wait(timeout: .now() + 0.4) == .timedOut {
                Diag.log("Akku-Prognose in der Vorschau ausgelassen (Berechnung > 0,4 s)")
                return trip
            }
            forecastCache.merge(box.get()) { $1 }
        }
        var changed = false
        let choices: [CPRouteChoice] = zip(trip.routeChoices, keys).map { choice, key in
            guard let key, let text = forecastCache[key] else { return choice }
            changed = true
            let info = (choice.additionalInformationVariants ?? []).map { "\($0) · \(text)" }
            let copy = CPRouteChoice(summaryVariants: choice.summaryVariants,
                                     additionalInformationVariants: info.isEmpty ? [text] : info,
                                     selectionSummaryVariants: choice.selectionSummaryVariants ?? [])
            copy.userInfo = choice.userInfo
            return copy
        }
        if forecastCache.count > 30 { forecastCache = [:] }
        guard changed else { return trip }
        let copy = CPTrip(origin: trip.origin, destination: trip.destination, routeChoices: choices)
        copy.userInfo = trip.userInfo
        return copy
    }

    /// Mapbox legt die Routen intern in `userInfo` ab (Typ nicht öffentlich) – per Spiegelung auslesen
    private static func mainRoute(in userInfo: Any?) -> Route? {
        let values: [Any]
        if let dict = userInfo as? [String: Any?] { values = dict.values.compactMap { $0 } }
        else if let dict = userInfo as? [String: Any] { values = Array(dict.values) }
        else { return nil }
        for value in values {
            for child in Mirror(reflecting: value).children where child.label == "navigationRoutes" {
                if let routes = child.value as? NavigationRoutes { return routes.mainRoute.route }
                if let optional = child.value as? NavigationRoutes? , let routes = optional { return routes.mainRoute.route }
            }
        }
        return nil
    }

    /// Route nicht berechenbar (z. B. kein Netz): Hinweis statt Stille
    nonisolated func carPlayManager(
        _ carPlayManager: CarPlayManager,
        didFailToFetchRouteBetween waypoints: [Waypoint]?,
        options: RouteOptions,
        error: Error
    ) -> CPNavigationAlert? {
        Diag.log("CarPlay: Route fehlgeschlagen – \(error.localizedDescription)")
        DispatchQueue.main.async { [weak self] in
            self?.autoStart = false
            self?.hideLoading()
        }
        return CPNavigationAlert(
            titleVariants: [String(localized: "Route konnte nicht berechnet werden"), String(localized: "Keine Route")],
            subtitleVariants: [String(localized: "Prüfe die Internetverbindung und versuche es erneut.")],
            image: UIImage(systemName: "wifi.exclamationmark"),
            primaryAction: CPAlertAction(title: "OK", style: .cancel) { _ in },
            secondaryAction: nil,
            duration: 8)
    }

    nonisolated func carPlayManager(_ carPlayManager: CarPlayManager, didSetup navigationMapView: NavigationMapView) {
        MainActor.assumeIsolated {
            browseOverlay?.stop()
            Satellite3DBuildings.install(
                on: navigationMapView.mapView,
                satellite: CarPlayFlyoverMirror.satellite
            )
            TrafficLayer.install(on: navigationMapView.mapView)
            let overlay = FriendOverlay(mapView: navigationMapView.mapView) { [weak self] in self?.friendsShown ?? true }
            overlay.start()
            browseOverlay = overlay
            navigationMapView.navigationCamera.cameraStateTransition = SmoothCameraTransition(navigationMapView.mapView)
            configureCamera(navigationMapView, navigating: false)
            frameStart(navigationMapView)
            autoHideButtons()
            browseRecenter?.cancel()
            browseRecenter = startAutoRecenter(navigationMapView)
            if CarPlayFlyoverMirror.isEnabled {
                let mirror = flyover ?? CarPlayFlyoverMirror(friendsVisible: { [weak self] in self?.friendsShown ?? true },
                                                       currentMap: { [weak self] in self?.displayedMap })
                flyover = mirror
                mirror.attach(to: navigationMapView)
            }
        }
    }

    nonisolated func carPlayManager(
        _ carPlayManager: CarPlayManager,
        didPresent navigationViewController: CarPlayNavigationViewController
    ) {
        MainActor.assumeIsolated {
            pauseAlerts()
            if #available(iOS 27, *) {
                hidePreviewPanel()   // Start über Mapbox' eigenen Weg: Fenster weg
                installOptionsPanel(navigationViewController)
            }
            navigationViewController.routeLineTracksTraversal = true
            guard let mapView = navigationViewController.navigationMapView?.mapView else { return }
            // Verkehr auf der Route wie auf dem iPhone: Mapbox schaltet ihn in CarPlay bei jedem Stil-Laden ab
            // (CarPlayNavigationViewController setzt showsTrafficOnRouteLine = false) – danach wieder einschalten
            navSubscriptions.removeAll()
            navigationViewController.navigationMapView?.showsTrafficOnRouteLine = true
            mapView.mapboxMap.onStyleLoaded.sink { [weak navigationViewController] _ in
                MainActor.assumeIsolated { navigationViewController?.navigationMapView?.showsTrafficOnRouteLine = true }
            }.store(in: &navSubscriptions)
            navigationOverlay?.stop()
            Satellite3DBuildings.install(
                on: mapView,
                satellite: CarPlayFlyoverMirror.satellite
            )
            TrafficLayer.install(on: mapView)
            let overlay = FriendOverlay(mapView: mapView) { [weak self] in self?.friendsShown ?? true }
            overlay.start()
            navigationOverlay = overlay
            if let navMap = navigationViewController.navigationMapView {
                navMap.showsAlternatives = false   // weiße Alternativroute in der Führung irritierte (21.12.)
                navZoom = nil
                overviewChosen = false
                let transition = SmoothCameraTransition(navMap.mapView)
                transition.zoomPinned = { [weak self] in
                    MainActor.assumeIsolated { self?.navZoom != nil || ManeuverGuidance.shared.isZoomed }
                }
                navMap.navigationCamera.cameraStateTransition = transition
                configureCamera(navMap, navigating: true)
                autoHideButtons()
                navRecenter?.cancel()
                navRecenter = startAutoRecenter(navMap)
                ManeuverGuidance.shared.applyZoom = { [weak self] zoom in self?.setManeuverZoom(zoom) }
                ManeuverGuidance.shared.userZoomed = { [weak self] in self?.navZoom != nil }
                // Vor Abbiegungen flacher statt 2D – große Karte, Dashboard und Kombiinstrument gleich
                ManeuverGuidance.shared.onProgress = { [weak self] progress in
                    NavigationZoom.applyManeuverPitch(carPlay: self?.navMap, progress: progress)
                    CarPlayDashboard.shared.applyManeuverPitch(progress)
                    if let zoom = self?.navMap?.mapView.mapboxMap.cameraState.zoom { CarPlayDashboard.shared.mirrorZoom(zoom) }
                    CarPlayDashboard.cluster.applyManeuverPitch(progress)
                }
                ManeuverGuidance.shared.start(navigationViewController)
                flyover?.showPreview(nil)
                flyover?.attach(to: navMap)
            }
        }
    }

    nonisolated func carPlayManager(
        _ carPlayManager: CarPlayManager,
        mapButtonsCompatibleWith traitCollection: UITraitCollection,
        in template: CPTemplate,
        for activity: CarPlayActivity
    ) -> [CPMapButton]? {
        MainActor.assumeIsolated {
            // Mapbox baut für Kartenansicht, Navigation und nach dem Ende je eine neue Vorlage – hier kommt jede
            // vorbei, bevor sie angezeigt wird. Vorher wurde das Ausblenden nur in Rückrufen gesetzt, die vor dem
            // Anlegen der Vorlage kamen: „Knöpfe mit der Leiste ausblenden“ blieb aus, die Knöpfe standen immer.
            if let map = template as? CPMapTemplate { Self.autoHide(map) }
            shownDetached = nil   // neue Vorlage: Ortungspfeil beim nächsten Takt neu abgleichen
            switch activity {
            case .browsing:
                return mapButtons()
            case .navigating:
                return navigationMapButtons()
            case .previewing:
                return previewMapButtons()
            case .panningInBrowsingMode, .panningInNavigationMode:
                return nil
            }
        }
    }

    nonisolated func carPlayManager(
        _ carPlayManager: CarPlayManager,
        leadingNavigationBarButtonsCompatibleWith traitCollection: UITraitCollection,
        in carPlayTemplate: CPMapTemplate,
        for activity: CarPlayActivity,
        cameraState: NavigationCameraState
    ) -> [CPBarButton]? {
        MainActor.assumeIsolated {
            // Links bleibt die Leiste frei (2D/3D sitzt rechts bei den Kartenknöpfen).
            // Während der Fahrt nur der Ansagen-Knopf wie bei Apple Karten. Mapbox' „Alternativen“ entfällt: nach dem
            // Start gab es dort praktisch nie eine Auswahl („Keine alternativen Routen“); schnellere Routen bieten wir
            // ohnehin per Hinweis an.
            switch activity {
            case .browsing: return browsingLeadingButtons()
            case .navigating: return [voiceButton(), orientationButton()]
            default: return nil
            }
        }
    }

    nonisolated func carPlayManager(
        _ carPlayManager: CarPlayManager,
        trailingNavigationBarButtonsCompatibleWith traitCollection: UITraitCollection,
        in template: CPMapTemplate,
        for activity: CarPlayActivity
    ) -> [CPBarButton]? {
        MainActor.assumeIsolated {
            switch activity {
            case .browsing:
                let search = CPBarButton(title: String(localized: "Suche")) { [weak self] _ in self?.showSearchHub() }
                let goals = CPBarButton(title: String(localized: "Ziele")) { [weak self] _ in
                    guard let self else { return }
                    CarPlayUI.shared.push(destinationsTemplate(), animated: true)
                }
                return [search, goals]
            case .navigating:
                // iOS 27: Stopp, Freunde und Beenden stecken im „…“ der Ankunftskarte – Knöpfe oben wären doppelt (01.12.).
                // Leeres Feld (nicht nil), sonst setzt Mapbox seinen eigenen „Beenden“-Knopf.
                if #available(iOS 27, *) { return [] }
                // „Beenden“ muss immer da sein (der Mapbox-Standardknopf entfällt, sobald wir die Leiste belegen).
                // Kein dauerhaftes Fenster über der Karte – Einladen und Stopp öffnen sich nur auf Knopfdruck.
                let end = CPBarButton(title: String(localized: "Beenden")) { [weak self] _ in self?.endNavigationIfNeeded() }
                if inviteDestination != nil, !AppModel.shared.friends.accepted.isEmpty || EVSettings.enabled {
                    let more = CPBarButton(title: String(localized: "Mehr")) { [weak self] _ in self?.showInviteList() }
                    return [more, end]
                }
                let stop = CPBarButton(title: String(localized: "Stopp")) { [weak self] _ in self?.showSearchHub() }
                return [stop, end]
            case .previewing:
                // „Anrufen“, wenn das Ziel eine Telefonnummer hat (Teil der früheren Ortskarte)
                guard let phone = previewPhone, let url = URL(string: "tel:" + phone.filter { !$0.isWhitespace }) else { return nil }
                return [CPBarButton(title: String(localized: "Anrufen")) { _ in UIApplication.shared.open(url) }]
            case .panningInBrowsingMode, .panningInNavigationMode:
                return nil
            }
        }
    }

    /// Routenvorschau: heranzoomen/verschieben, um die Strecke genau anzusehen; „Übersicht“ rahmt wieder alles ein
    /// (eine andere Route wählen tut das auch – framePreview). 17.11.
    private func previewMapButtons() -> [CPMapButton] {
        let config = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        let overview = CPMapButton { [weak self] _ in self?.framePreview(self?.previewRoutes) }
        overview.image = UIImage(systemName: "point.topleft.down.to.point.bottomright.curvepath", withConfiguration: config)
        let plus = CPMapButton { [weak self] _ in self?.zoomPreview(by: 1) }
        plus.image = UIImage(systemName: "plus", withConfiguration: config)
        let minus = CPMapButton { [weak self] _ in self?.zoomPreview(by: -1) }
        minus.image = UIImage(systemName: "minus", withConfiguration: config)
        return [overview, plus, minus]
    }

    private func zoomPreview(by delta: Double) {
        guard let map = browseMap?.mapView, let zoom = map.mapboxMap?.cameraState.zoom else { return }
        lastMapInteraction = Date()
        map.camera.ease(to: CameraOptions(zoom: min(max(zoom + delta, 3), maxZoom)), duration: 0.3)
    }

    nonisolated func carPlayManager(
        _ carPlayManager: CarPlayManager,
        selectedPreviewFor trip: CPTrip,
        using routeChoice: CPRouteChoice
    ) {
        MainActor.assumeIsolated {
            // Läuft schon die Navigation, ist das eine verspätete Auswahl aus der Vorschau (03.11.: kam nach einem
            // Hänger 11 s nach dem Start an) – keine neue Vorschau über die laufende Fahrt legen
            guard manager.carPlayNavigationViewController == nil else {
                Diag.log("Routenvorschau während der Navigation ignoriert")
                return
            }
            if #available(iOS 27, *) { showPreviewPanel(selected: routeChoice) } else { splitRoutesIfNeeded(trip) }
            framePreview(routeChoice.navigationRoutes)
            flyover?.showPreview(routeChoice.navigationRoutes, padding: browseMap?.viewportPadding ?? .zero)
            refreshFriends()
        }
    }

    // MARK: Vorschau als eigenes Fenster (iOS 27: CPMapPanel)

    /// Wie Apple Karten: Ziel, Öffnungszeiten, Anrufen, Routen zur Wahl und „Starten“ in einem Fenster. CarPlays
    /// Standard-Vorschau (CPTrip) zeigt nur Name, Adresse und Routentexte – darum wird sie durch ein eigenes Panel
    /// ersetzt. Mapbox bleibt im Vorschau-Zustand (Zurück-Knopf, Routenlinien); Auswahl und Start gehen an Mapbox.
    @available(iOS 27, *)
    private func showPreviewPanel(selected: CPRouteChoice) {
        guard let trip = previewTrip, let template = manager.interfaceController?.topTemplate as? CPMapTemplate else { return }
        let choice = trip.routeChoices.first { $0 === selected } ?? selected
        previewChoice = choice
        template.hideTripPreviews()
        let panel = Self.previewPanel(trip: trip, selected: choice, destination: pendingDestination, suggestion: activeSuggestion,
                                      status: previewStatus, phone: previewPhone, details: previewDetails,
            select: { [weak self] other in
                guard let self, let template = manager.interfaceController?.topTemplate as? CPMapTemplate else { return }
                manager.mapTemplate(template, selectedPreviewFor: trip, using: other)   // Mapbox hebt die Route hervor
            },
            start: { [weak self] in
                guard let self, let template = manager.interfaceController?.topTemplate as? CPMapTemplate else { return }
                hidePreviewPanel()
                pauseAlerts()
                manager.mapTemplate(template, startedTrip: trip, using: choice)
            })
        // Neu zeigen (andere Route gewählt, Details nachgeladen): erst das alte Fenster schließen. Vorher meldete CarPlay
        // „A panel is already visible“, und das Fenster blieb auf dem alten Stand (Log 23. und 27.11.).
        let show = {
            template.showPanel(panel) { ok, error in if !ok { Diag.log("CarPlay-Vorschaufenster fehlgeschlagen: \(error?.localizedDescription ?? "?")") } }
        }
        if previewPanelShown { template.hidePanel { _, _ in show() } } else { show() }
        previewPanelShown = true
    }

    /// „…“ auf der Ankunftskarte (wie Apple Karten): Stopp, Bescheid geben, Gefahr melden, Mitfahrer, Beenden
    @available(iOS 27, *)
    private func installOptionsPanel(_ controller: CarPlayNavigationViewController) {
        guard let session = Mirror(reflecting: controller).descendant("carSession") as? CPNavigationSession else { return }
        func item(_ text: String, _ detail: String?, _ symbol: String, _ action: @escaping () -> Void) -> CPMapPanelItem {
            let item = CPListItem(text: text, detailText: detail, image: UIImage(systemName: symbol))
            item.handler = { _, done in
                (CarPlayController.shared.manager.interfaceController?.rootTemplate as? CPMapTemplate)?.hidePanel(completion: nil)
                action(); done()
            }
            return CPMapPanelItem(listItem: item)
        }
        var items = [item(String(localized: "Stopp hinzufügen"), nil, "plus.circle.fill") { [weak self] in self?.showSearchHub() }]
        if inviteDestination != nil, !AppModel.shared.friends.accepted.isEmpty || EVSettings.enabled {   // wie früher „Mehr“
            items.append(item(String(localized: "Mehr"), String(localized: "Freunde, Konvoi, Laden"),
                              "person.2.fill") { [weak self] in self?.showInviteList() })
        }
        items.append(item(String(localized: "Gefahr melden"), String(localized: "Warnt andere Meeterz-Fahrer"),
                          "exclamationmark.triangle.fill") { [weak self] in self?.showHazardReport() })
        let end = CPTextButton(title: String(localized: "Route beenden"), textStyle: .cancel) { [weak self] _ in
            (CarPlayController.shared.manager.interfaceController?.rootTemplate as? CPMapTemplate)?.hidePanel(completion: nil)
            self?.endNavigationIfNeeded()
        }
        let progress = navigationProvider.mapboxNavigation.navigation().currentRouteProgress?.routeProgress
        let estimates = CPTravelEstimates(distanceRemaining: ManeuverGuidance.rounded(Measurement(value: progress?.distanceRemaining ?? 0, unit: UnitLength.meters)),
                                          timeRemaining: progress?.durationRemaining ?? 0)
        let panel = CPMapPanel(title: nil, sections: [CPMapPanelSection(title: nil, items: items)],
                               buttonConfiguration: CPMapPanelButtonConfiguration(primaryAction: end, secondaryButton: nil, travelEstimates: estimates))
        session.optionsPanel = panel
        CarPlayEstimates.optionsPanel = panel   // Ankunftsangabe läuft mit
    }

    @available(iOS 27, *)
    private func hidePreviewPanel() {
        guard previewPanelShown else { return }
        previewPanelShown = false
        (manager.interfaceController?.rootTemplate as? CPMapTemplate)?.hidePanel(completion: nil)
        (manager.interfaceController?.topTemplate as? CPMapTemplate)?.hidePanel(completion: nil)
    }

    @available(iOS 27, *)
    private static func previewPanel(trip: CPTrip, selected: CPRouteChoice, destination: Place?, suggestion: RouteSuggestions.Suggestion?,
                                     status: String?, phone: String?, details: SearchService.Details?,
                                     select: @escaping (CPRouteChoice) -> Void, start: @escaping () -> Void) -> CPMapPanel {
        let route = mainRoute(in: selected.userInfo)
        let eta = Date().addingTimeInterval(route?.expectedTravelTime ?? 0)
        func info(_ text: String, _ detail: String?, _ symbol: String, handler: (() -> Void)? = nil) -> CPMapPanelItem {
            let item = CPListItem(text: text, detailText: detail, image: UIImage(systemName: symbol))
            if let handler { item.handler = { _, done in handler(); done() } }
            // Nicht deaktivieren: CarPlay zeigt deaktivierte Zeilen fast unsichtbar grau (Foto 22.11.)
            return CPMapPanelItem(listItem: item)
        }
        // Kopf: Name und was es ist / wo es liegt (beim Termin: Termin und Adresse)
        let reason = suggestion?.reasonText
        let name = suggestion?.title ?? destination?.name ?? trip.destination.name ?? ""
        let address = oneLine(destination?.address ?? suggestion?.place.address ?? "")
        let head = [reason, details?.category, address.isEmpty || address == name ? nil : address].compactMap { $0 }.joined(separator: " · ")
        var items = [info(name, head.isEmpty ? nil : head, reason == nil ? "mappin.circle.fill" : "calendar")]
        // Öffnungszeiten – mit Blick auf die Ankunft
        if let status {
            let closed = details?.openNow(eta) == false
            items.append(info(status, closed ? String(localized: "Bei Ankunft um \(ActivityFormat.time(eta)) geschlossen") : nil,
                              closed ? "clock.badge.exclamationmark" : "clock"))
        }
        if let phone, let url = URL(string: "tel:" + phone.filter { !$0.isWhitespace }) {
            items.append(info(String(localized: "Anrufen"), phone, "phone.fill") { UIApplication.shared.open(url) })
        }
        var sections = [CPMapPanelSection(title: nil, items: items)]
        if trip.routeChoices.count > 1 {
            let routes = trip.routeChoices.map { choice in
                CPMapPanelItem(routeChoice: choice) { _, done in select(choice); done() }
            }
            sections.append(CPMapPanelSection(title: String(localized: "Routen"), items: routes))
        }
        let estimates = CPTravelEstimates(distanceRemaining: ManeuverGuidance.rounded(Measurement(value: route?.distance ?? 0, unit: UnitLength.meters)),
                                          timeRemaining: route?.expectedTravelTime ?? 0)
        let startButton = CPTextButton(title: String(localized: "Starten"), textStyle: .confirm) { _ in start() }
        let panel = CPMapPanel(title: nil, sections: sections,
                               buttonConfiguration: CPMapPanelButtonConfiguration(primaryAction: startButton, secondaryButton: nil, travelEstimates: estimates))
        panel.showsCloseButton = false   // zurück geht über „Zurück“ oben (Mapbox beendet dann die Vorschau)
        return panel
    }

    /// Mehrere Routen: je Route eine eigene Vorschau, zwischen denen man mit den Pfeilen der Auswahlkarte blättert
    /// („1 von 3“) – so wie in einer Liste untereinander, aber ohne dass die Karte verdeckt wird. Die eingebettete
    /// Routenliste wie bei Apple Karten bekommen andere Apps von CarPlay nicht.
    private func splitRoutesIfNeeded(_ trip: CPTrip) {
        guard trip.routeChoices.count > 1, !splitTrips.contains(where: { $0 === trip }),
              manager.carPlayNavigationViewController == nil,
              let template = manager.interfaceController?.topTemplate as? CPMapTemplate else { return }
        let trips = trip.routeChoices.map { choice -> CPTrip in
            let single = CPTrip(origin: trip.origin, destination: trip.destination, routeChoices: [choice])
            single.userInfo = trip.userInfo
            return single
        }
        splitTrips = trips
        let text = CPTripPreviewTextConfiguration(startButtonTitle: String(localized: "Starten"),
                                                  additionalRoutesButtonTitle: nil, overviewButtonTitle: nil)
        template.showTripPreviews(trips, selectedTrip: trips.first, textConfiguration: text)
        for (single, choice) in zip(trips, trip.routeChoices) {
            guard let route = Self.mainRoute(in: choice.userInfo) else { continue }
            template.updateEstimates(CPTravelEstimates(distanceRemaining: ManeuverGuidance.rounded(Measurement(value: route.distance, unit: UnitLength.meters)),
                                                       timeRemaining: route.expectedTravelTime), for: single)
        }
        Diag.log("Routenvorschau: \(trips.count) Routen zum Blättern")
    }

    nonisolated func carPlayManagerDidCancelPreview(_ carPlayManager: CarPlayManager) {
        MainActor.assumeIsolated {
            if activeSuggestion != nil {
                activeSuggestion = nil
                RouteSuggestions.shared.dismissCurrent()
            }
            splitTrips = []
            if #available(iOS 27, *) { hidePreviewPanel() }
            framePreview(nil)
            flyover?.showPreview(nil)
            refreshFriends()
        }
    }

    /// Routenvorschau so rahmen, dass CarPlays Auswahlkarte (links) die Routen nicht verdeckt. Mapbox rahmte über die
    /// ganze Breite – die Routen lagen zur Hälfte unter der Karte. Dazu „+2 Min“ an den Alternativen wie Apple Karten.
    private func framePreview(_ routes: NavigationRoutes?) {
        previewRoutes = routes
        CarPlayFlyoverMirror.setPreview(routes != nil, suggestion: false)
        guard let map = browseMap else { return }
        if previewPaddingBefore == nil { previewPaddingBefore = map.viewportPadding }
        guard let routes else {
            if let before = previewPaddingBefore { map.viewportPadding = before }
            previewPaddingBefore = nil
            return
        }
        let w = map.bounds.width, h = map.bounds.height
        let panel = w > h ? max(w * 0.42, 260) : 0
        let safe = map.mapView.safeAreaInsets
        // Meldet CarPlay die Auswahlkarte schon über den sicheren Bereich, nichts doppelt abziehen
        let left = max(0, panel - safe.left) + 24
        // Infofenster des Vorschlags (rechts oben): Route darunter einrahmen, damit es sie nie verdeckt
        let top = max(30, (suggestionCard?.frame.maxY ?? 0) + 12)
        map.viewportPadding = UIEdgeInsets(top: top, left: left, bottom: 30, right: 30)
        map.showcase(routes, routeAnnotationKinds: [.relativeDurationsOnAlternative], animated: true, duration: 0.5)
        Diag.log("Routenvorschau: \(Int(w))×\(Int(h)), sicherer Bereich links \(Int(safe.left)), Rand links \(Int(left))")
    }

    nonisolated func carPlayManagerDidBeginNavigation(_ carPlayManager: CarPlayManager) {
        MainActor.assumeIsolated {
            if let suggestion = activeSuggestion { Diag.log("Routenvorschlag angenommen: \(suggestion.title)") }
            activeSuggestion = nil
            // Erst „Fahrt läuft“, dann Vorschau schließen – sonst sprang die Karte kurz zu Flyover zurück
            let flyoverBefore = CarPlayFlyoverMirror.isEnabled
            CarPlayFlyoverMirror.navigating = true
            framePreview(nil)
            pauseAlerts()
            if flyoverBefore { applyMapStyle() }   // Flyover → Satellit für die Fahrt
            let coordinator = AppModel.shared.navigation
            if !coordinator.isNavigating {
                coordinator.didBeginOnCarPlay(destination: pendingDestination)
            }
            // Akku-Kästchen, sobald die Navigationsansicht steht
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                ChargeMonitor.shared.updateForecast()
            }
            refreshFriends()
            announceFriendsHeadingToDestination()
            // E-Auto: kurz warten, bis Restweg berechnet ist, dann prüfen, ob der Akku reicht
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                self?.checkCharge(askBattery: true)
            }
        }
    }

    nonisolated func carPlayManagerDidEndNavigation(_ carPlayManager: CarPlayManager, byCanceling canceled: Bool) {
        MainActor.assumeIsolated {
            Diag.log("CarPlay: Navigation beendet (\(canceled ? "abgebrochen" : "am Ziel")), Browse-Karte im Fenster: \(carPlayManager.carPlayMapViewController?.navigationMapView.window != nil), Flyover: \(flyover != nil)")
            pauseAlerts()
            navigationEndedAt = Date()
            navigationOverlay?.stop()
            navigationOverlay = nil
            navSubscriptions.removeAll()
            navRecenter?.cancel(); navRecenter = nil
            ManeuverGuidance.shared.stop()
            navZoom = nil
            overviewChosen = false
            autoHideButtons()
            CarPlayFlyoverMirror.navigating = false
            if CarPlayFlyoverMirror.chosen { applyMapStyle() }   // zurück zu Flyover
            if let browseMap = carPlayManager.carPlayMapViewController?.navigationMapView {
                flyover?.attach(to: browseMap)
            }
            pendingDestination = nil
            ConvoyTracker.shared.reset()
            AppModel.shared.navigation.stop()
            refreshFriends()
        }
    }

    /// Ankunft: Mapbox blendet dafür eine Auswahl ein (schließt eine offene, öffnet sofort die neue – ohne auf CarPlay
    /// zu warten, an unserer Warteschlange vorbei). Am Ziel beenden wir die Navigation stattdessen direkt (ohne
    /// Klick und ohne Feedback-Frage). Am Zwischenziel (Ladestopp) zeigen wir einen eigenen, kurzen Hinweis über die
    /// Warteschlange – der verdeckt auch die Ladeanzeige nicht, bis man „Weiter“ tippt.
    nonisolated func carPlayManager(_ carPlayManager: CarPlayManager, shouldPresentArrivalUIFor waypoint: Waypoint) -> Bool {
        MainActor.assumeIsolated {
            let final = AppModel.shared.navigation.destination.map { $0.coordinate.distance(to: waypoint.coordinate) < 150 } ?? true
            if final {
                // Am Ziel: Navigation direkt beenden – ohne Auswahl „Navigation beenden / Fahrt bewerten“
                Diag.log("Ziel erreicht – Navigation beendet")
                pauseAlerts()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1.5))   // Mapbox die Ankunftsansage zu Ende bringen lassen
                    guard let self, self.manager.currentActivity == .navigating else { return }
                    self.pauseAlerts()
                    self.manager.carPlayNavigationViewController?.exitNavigation(byCanceling: false)
                }
                return false
            }
            presentStopArrival(waypoint)
            return false
        }
    }

    private func presentStopArrival(_ waypoint: Waypoint) {
        let stop = ChargingSession.shared.plan?.stops.first { $0.site.coordinate.distance(to: waypoint.coordinate) < 300 }
        let title = stop.map { String(localized: "Ladestopp erreicht: \($0.site.title)") } ?? String(localized: "Angekommen: \(waypoint.name ?? String(localized: "Zwischenziel"))")
        let subtitle = stop.map { String(localized: "Laden bis \(Int($0.departurePercent.rounded(.up)) + 1) % · ca. \(Int(($0.chargeTime / 60).rounded())) Min.") }
        Diag.log(title)
        Task { @MainActor in
            guard await self.waitForAlertSlot(timeout: 20) else { return }
            let ok = CPAlertAction(title: "OK", style: .cancel) { _ in }
            let alert = CPNavigationAlert(titleVariants: [title], subtitleVariants: subtitle.map { [$0] },
                                          image: UIImage(systemName: stop != nil ? "bolt.car.fill" : "mappin.circle.fill"),
                                          primaryAction: ok, secondaryAction: nil, duration: 10)
            CarPlayUI.shared.alert(alert)
        }
    }
}

extension CarPlayController: CPSessionConfigurationDelegate {
    nonisolated func sessionConfiguration(
        _ sessionConfiguration: CPSessionConfiguration,
        limitedUserInterfacesChanged limitedUserInterfaces: CPLimitableUserInterface
    ) {
        MainActor.assumeIsolated {
            Diag.log("CarPlay: vom Auto gesperrt jetzt \(Self.describe(limitedUserInterfaces))")
        }
    }

    static func describe(_ limits: CPLimitableUserInterface) -> String {
        var parts: [String] = []
        if limits.contains(.keyboard) { parts.append(String(localized: "Tastatur")) }
        if limits.contains(.lists) { parts.append(String(localized: "Listen")) }
        return parts.isEmpty ? "nichts" : parts.joined(separator: ", ")
    }
}

/// Ziel-Markierung mit Ladekreis und Namen, solange die Route berechnet wird
final class RouteLoadingView: UIView {
    init(title: String) {
        super.init(frame: CGRect(x: 0, y: 0, width: 180, height: 84))
        isUserInteractionEnabled = false

        let ring = UIView(frame: CGRect(x: 66, y: 0, width: 48, height: 48))
        ring.backgroundColor = UIColor(red: 0.024, green: 0.165, blue: 0.196, alpha: 0.9)
        ring.layer.cornerRadius = 24
        ring.layer.borderColor = Theme.mintUI.cgColor
        ring.layer.borderWidth = 2
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = .white
        spinner.center = CGPoint(x: 24, y: 24)
        spinner.startAnimating()
        ring.addSubview(spinner)
        addSubview(ring)

        let label = UILabel(frame: CGRect(x: 0, y: 54, width: 180, height: 24))
        label.text = title
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .white
        label.backgroundColor = UIColor(red: 0.024, green: 0.165, blue: 0.196, alpha: 0.9)
        label.layer.cornerRadius = 12
        label.layer.masksToBounds = true
        let width = min(180, label.intrinsicContentSize.width + 20)
        label.frame = CGRect(x: (180 - width) / 2, y: 54, width: width, height: 24)
        addSubview(label)
    }

    required init?(coder: NSCoder) { nil }
}

/// Ergebnis der Vorschau-Prognose zwischen Hintergrund und wartendem Hauptthread
private final class ForecastBox: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String: String] = [:]
    func set(_ t: [String: String]) { lock.lock(); texts = t; lock.unlock() }
    func get() -> [String: String] { lock.lock(); defer { lock.unlock() }; return texts }
}


/// Kamera ohne Animation auf den jetzigen Standort (nach einer Pause im Hintergrund)
@MainActor
enum CameraCatchUp {
    /// Springt direkt auf die Folgekamera (Position, Zoom, Neigung). Vorher nur der Mittelpunkt: Im Hintergrund
    /// (Dashboard noch nicht aktiv) stand die Kamerafahrt vom Startwert aus noch, cancelAnimations brach sie ab, und das
    /// Dashboard blieb auf der Weltansicht, Zoom 3,3 (15.12.).
    static func jump(_ map: NavigationMapView) {
        guard let here = AppModel.shared.location.lastLocation, here.horizontalAccuracy >= 0,
              map.navigationCamera.currentCameraState == .following else { return }
        let camera = map.mapView.mapboxMap.cameraState
        var target = (map.navigationCamera.viewportDataSource as? CarPlayViewportDataSource)?
            .currentNavigationCameraOptions.followingCamera ?? CameraOptions()
        target.center = here.coordinate
        target.bearing = !MapPreferences.northUp && here.course >= 0 && here.speed > 2 ? here.course : camera.bearing
        if target.zoom == nil, camera.zoom < 10 { target.zoom = 15.5 }
        target.anchor = nil
        map.mapView.camera.cancelAnimations()
        map.mapView.mapboxMap.setCamera(to: target)
    }
}
