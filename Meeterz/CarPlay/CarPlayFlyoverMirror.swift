import UIKit
import MapKit
import CarPlay
import ObjectiveC
import Combine
import CoreLocation
import MapboxMaps
import MapboxNavigationCore
import MapboxDirections

/// Apple-Flyover-Karte auf CarPlay.
///
/// Die Mapbox-Navigation (Abbiegehinweise, Routenvorschau, Ankunft, Umleitung …) läuft unverändert weiter.
/// Über ihre Karte legen wir eine MapKit-Karte mit Flyover-Satellitenbild, deren Kamera der Mapbox-Kamera folgt.
/// Route, Standort, Freunde und Treffpunkte zeichnet die MapKit-Karte selbst – so passen sie genau auf das Bild.
@MainActor
final class CarPlayFlyoverMirror: NSObject, MKMapViewDelegate {
    /// In den iPhone-Einstellungen („Karte in CarPlay“) abschaltbar
    /// Standard ist jetzt die Mapbox-Satellitenkarte (echte Navigationskarte, flüssig, alles aus einem Guss).
    /// Flyover bleibt als experimentelle Wahl. Einmalig umgestellt – auch wer Flyover vorher gewählt hatte.
    static var isEnabled: Bool {
        let d = UserDefaults.standard
        if !d.bool(forKey: "carplay.flyover.migrated2") {
            d.set(true, forKey: "carplay.flyover.migrated2")
            d.set(false, forKey: "carplay.flyover")
            d.set(true, forKey: "carplay.satellite")
        }
        return d.object(forKey: "carplay.flyover") as? Bool ?? false
    }

    let mapView = MKMapView()

    private let friendsVisible: () -> Bool
    private weak var mapbox: NavigationMapView?
    private struct WeakMap { weak var map: MapView? }
    /// Mapbox-Karten, deren Zeichnen wir abgeschaltet haben (werden beim Abschalten von Flyover wiederhergestellt)
    private var suppressed: [WeakMap] = []
    private var cameraToken: Cancelable?
    private var lastApply = Date.distantPast
    private var cameraHeading: CLLocationDirection = 0
    private var subscriptions = Set<AnyCancellable>()
    private var timer: Timer?
    private var attachTask: Task<Void, Never>?
    private var trailing: Task<Void, Never>?
    private var syncTimer: Timer?
    /// Gleicht die Kamera bei jedem Bild des Autodisplays ab (vorher 10-mal pro Sekunde – ruckelte wie ein Daumenkino)
    private var displayLink: CADisplayLink?
    private var linkTask: Task<Void, Never>?
    private var tickWatch: Timer?
    private var lastTick = Date()
    private struct CameraKey: Equatable { let lat, lng, zoom, bearing, pitch, top, bottom: Double }
    private var lastCamera: CameraKey?
    private var puckToken: Cancelable?
    /// Weich animierter Standort des Mapbox-Pfeils (statt roher GPS-Sprünge)
    private var puck: (coordinate: CLLocationCoordinate2D, bearing: Double?)?

    private var activeRoutes: NavigationRoutes?
    private var previewRoutes: NavigationRoutes?
    private var routeOverlays: [MKOverlay] = []
    private var friendOverlays: [MKOverlay] = []
    private var pins: [String: MapPin] = [:]
    private var userArrow: UIImageView?

    /// Eigene Ebene über der 3D-Karte: Route und Standortpfeil.
    /// MapKit legt Linien auf den Boden – Flyover-Bäume und -Gebäude verdecken sie dann (nah herangezoomt
    /// verschwand die Route). In dieser Ebene liegt sie immer obenauf, wie bei Apple Karten.
    private let routeView = UIView()
    private let casingLayer = CAShapeLayer()
    private let lineLayer = CAShapeLayer()
    private let arrowLayer = CALayer()
    /// Hauptroute, auf höchstens 25 m Punktabstand verdichtet (sonst fielen lange Geraden hinter der Kamera weg)
    private var mainLine: [CLLocationCoordinate2D] = []
    /// Verkehrslage je Abschnitt (gilt vom Punkt i bis i+1), gleich lang wie `mainLine`
    private var mainLevels: [CongestionLevel] = []
    /// Verkehrsfarben über der blauen Linie (wie Mapbox/Apple Karten: zäh, stockend, Stau)
    private let trafficLayers: [(CongestionLevel, CAShapeLayer)] = [
        (.moderate, CAShapeLayer()), (.heavy, CAShapeLayer()), (.severe, CAShapeLayer()),
    ]

    /// Die Mapbox-Karte, die gerade auf dem Autodisplay ist (Navigation oder Kartenansicht)
    private let currentMap: () -> NavigationMapView?
    private var lastReattach = Date.distantPast

    init(friendsVisible: @escaping () -> Bool, currentMap: @escaping () -> NavigationMapView? = { nil }) {
        self.friendsVisible = friendsVisible
        self.currentMap = currentMap
        super.init()
        mapView.delegate = self
        mapView.mapType = .hybridFlyover
        mapView.showsUserLocation = true
        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.isUserInteractionEnabled = false      // Bedienung läuft über CarPlay (und damit die Mapbox-Kamera)
        mapView.pointOfInterestFilter = MKPointOfInterestFilter(including: [.restaurant, .cafe, .parking, .gasStation, .publicTransport, .hospital])
        routeView.isUserInteractionEnabled = false
        routeView.backgroundColor = .clear
        for layer in [casingLayer, lineLayer] {
            layer.fillColor = nil
            layer.lineCap = .round
            layer.lineJoin = .round
            routeView.layer.addSublayer(layer)
        }
        casingLayer.strokeColor = UIColor(red: 0.02, green: 0.04, blue: 0.07, alpha: 0.92).cgColor
        casingLayer.lineWidth = 14
        lineLayer.strokeColor = UIColor(red: 0.20, green: 0.55, blue: 1.0, alpha: 1).cgColor
        lineLayer.lineWidth = 10
        for (level, layer) in trafficLayers {
            layer.fillColor = nil
            layer.lineCap = .round
            layer.lineJoin = .round
            layer.lineWidth = 10
            layer.strokeColor = Self.trafficColor(level).cgColor
            routeView.layer.addSublayer(layer)
        }
        arrowLayer.contents = Self.arrowImage.cgImage
        arrowLayer.bounds = CGRect(x: 0, y: 0, width: 52, height: 52)
        // Weit nach vorn: gekippt ragt sonst die hintere Hälfte des Pfeils „unter“ die Routenlinie
        arrowLayer.zPosition = 1_000
        arrowLayer.contentsScale = UIScreen.main.scale
        arrowLayer.isHidden = true
        routeView.layer.addSublayer(arrowLayer)
        observeRoutes()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshFriends() }
        }
        refreshFriends()
    }

    // MARK: Einbinden

    /// Legt die Flyover-Karte direkt über die Mapbox-Karte (unter Tempolimit, Straßenname und Co.) und folgt ihrer Kamera.
    func attach(to navigationMapView: NavigationMapView) {
        attachTask?.cancel()
        attachTask = Task { @MainActor [weak self] in
            // Die Ansicht hängt kurz nach dem Aufbau noch nicht im Fenster
            for _ in 0..<40 {
                guard let self, !Task.isCancelled else { return }
                if let parent = navigationMapView.superview, navigationMapView.window != nil {
                    self.install(in: parent, above: navigationMapView)
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            Diag.log("Flyover: Mapbox-Karte nach 10 s nicht im Fenster – nicht eingehängt")
        }
    }

    private func install(in parent: UIView, above navigationMapView: NavigationMapView) {
        // Die vorherige Karte (Browsen unter der Navigation) bleibt ausgeblendet – sie ist ebenfalls verdeckt
        suppressed.append(WeakMap(map: navigationMapView.mapView))
        mapbox = navigationMapView
        // Die Mapbox-Karte liegt komplett unter der Flyover-Karte: ihre Ebenen nicht mehr zeichnen.
        // Sonst rendert das Autodisplay zwei 3D-Satellitenkarten gleichzeitig – das ließ die Navigation haken.
        HiddenMapboxRendering.suppress(navigationMapView.mapView)
        mapView.removeFromSuperview()
        mapView.translatesAutoresizingMaskIntoConstraints = false
        parent.insertSubview(mapView, aboveSubview: navigationMapView)
        NSLayoutConstraint.activate([
            mapView.leadingAnchor.constraint(equalTo: navigationMapView.leadingAnchor),
            mapView.trailingAnchor.constraint(equalTo: navigationMapView.trailingAnchor),
            mapView.topAnchor.constraint(equalTo: navigationMapView.topAnchor),
            mapView.bottomAnchor.constraint(equalTo: navigationMapView.bottomAnchor),
        ])
        routeView.removeFromSuperview()
        routeView.translatesAutoresizingMaskIntoConstraints = false
        parent.insertSubview(routeView, aboveSubview: mapView)
        NSLayoutConstraint.activate([
            routeView.leadingAnchor.constraint(equalTo: mapView.leadingAnchor),
            routeView.trailingAnchor.constraint(equalTo: mapView.trailingAnchor),
            routeView.topAnchor.constraint(equalTo: mapView.topAnchor),
            routeView.bottomAnchor.constraint(equalTo: mapView.bottomAnchor),
        ])
        parent.layoutIfNeeded()

        cameraToken?.cancel()
        // Im selben Takt wie die Mapbox-Kamera nachziehen: vorher lief ein eigener Bildtakt daneben. Kam er mal vor,
        // mal nach dem Mapbox-Bild, sah die Fahrt ruckelig aus (doppelte und übersprungene Kameraschritte).
        cameraToken = navigationMapView.mapView.mapboxMap.onCameraChanged.observe { [weak self] _ in
            MainActor.assumeIsolated { self?.syncCamera() }
        }
        syncTimer?.invalidate()
        syncTimer = nil
        puckToken?.cancel()
        puckToken = navigationMapView.mapView.location.onPuckRender.observe { [weak self] data in
            MainActor.assumeIsolated {
                self?.puck = (data.location.coordinate, data.location.bearing)
                self?.updateArrowLayer()
            }
        }
        lastCamera = nil
        startDisplayLink()
        if let state = navigationMapView.mapView.mapboxMap?.cameraState { apply(state, force: true) }
        redrawRoutes()
    }

    /// Bildtakt des Autodisplays. Wichtig: der Takt muss vom CarPlay-Bildschirm kommen. Hing die Karte beim
    /// Einbinden noch nicht im Fenster, lief er früher über den iPhone-Bildschirm – und blieb stehen, sobald das
    /// iPhone gesperrt war: die Flyover-Karte fror ein, bis CarPlay neu verbunden wurde.
    private func startDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        linkTask?.cancel()
        linkTask = Task { @MainActor [weak self] in
            for _ in 0..<40 {
                guard let self, !Task.isCancelled else { return }
                if let screen = self.mapView.window?.screen {
                    let link = screen.displayLink(withTarget: self, selector: #selector(self.frameTick))
                    link?.add(to: .main, forMode: .common)
                    self.displayLink = link
                    self.lastTick = Date()
                    Diag.log("Flyover: Bildtakt vom Autodisplay (\(Int(screen.bounds.width))×\(Int(screen.bounds.height)), \(screen.maximumFramesPerSecond) fps)")
                    self.watchTicks()
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            Diag.log("Flyover: Karte hängt in keinem Fenster – kein Bildtakt")
        }
    }

    /// Meldet (und behebt), falls der Bildtakt trotzdem aussetzt – z. B. wenn das Autodisplay neu aufgebaut wurde
    private func watchTicks() {
        tickWatch?.invalidate()
        tickWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.mapView.window else { return }
                // Im Hintergrund (z. B. Rückfahrkamera oder Radio des Autos im Vordergrund) pausiert der Takt zu Recht
                let scene = (window as? CPWindow)?.templateApplicationScene
                guard scene?.activationState == .foregroundActive else { return }
                guard Date().timeIntervalSince(self.lastTick) > 3 else { return }
                let screen = window.screen as UIScreen?
                Diag.log("Flyover: Bildtakt ausgesetzt (Fenster-Bildschirm \(screen.map { "\(Int($0.bounds.width))×\(Int($0.bounds.height))" } ?? "–")) – neu verbunden")
                self.startDisplayLink()
            }
        }
    }

    /// Sekunden seit dem letzten Bild der Flyover-Karte (nur sinnvoll, solange sie eingehängt ist)
    var frameAge: TimeInterval { mapView.window == nil ? 0 : Date().timeIntervalSince(lastTick) }

    /// Für das Protokoll: wem folgt Flyover, hängt es im Fenster, läuft der Bildtakt
    var diagnostics: String {
        let target = mapbox.map { $0.window != nil ? "Karte im Fenster" : "Karte ohne Fenster" } ?? "keine Karte"
        return "folgt \(target), eigenes Fenster: \(mapView.window != nil), letztes Bild vor \(String(format: "%.1f", Date().timeIntervalSince(lastTick))) s"
    }

    func detach() {
        linkTask?.cancel()
        tickWatch?.invalidate()
        tickWatch = nil
        attachTask?.cancel()
        cameraToken?.cancel()
        cameraToken = nil
        syncTimer?.invalidate()
        displayLink?.invalidate()
        displayLink = nil
        puckToken?.cancel()
        puckToken = nil
        trailing?.cancel()
        timer?.invalidate()
        timer = nil
        subscriptions.removeAll()
        for entry in suppressed { if let map = entry.map { HiddenMapboxRendering.restore(map) } }
        suppressed = []
        mapView.removeFromSuperview()
        routeView.removeFromSuperview()
    }

    // MARK: Kamera

    /// Übersetzt die Mapbox-Kamera (Mitte, Zoom, Drehung, Neigung, Rand) in eine MapKit-Kamera.
    /// Pro Bild: Kamera nur übernehmen, wenn sie sich bewegt hat; Pfeil immer nachführen
    @objc private func frameTick() {
        MainActor.assumeIsolated {
            lastTick = Date()
            DriveHealth.shared.frame()
            // Die Karte, der wir folgen, ist nicht mehr auf dem Display (z. B. Navigation am Ziel beendet, ohne
            // dass CarPlay das meldet): sie bewegt sich nicht mehr, das Flyover-Bild stand still. Neu einhängen.
            // Ebenso, wenn eine andere Karte die sichtbare ist: Beim Start einer Route hängt die Navigationskarte erst
            // einen Moment später im Fenster. Hatte sich Flyover bis dahin an die Browse-Karte gehängt (die verdeckt im
            // Fenster bleibt), folgte es der falschen Kamera – Pfeil am Rand, Route schief (Fahrt am 27.10., 18:18).
            if Date().timeIntervalSince(lastReattach) > 1, let map = currentMap(), map.window != nil, map !== mapbox {
                lastReattach = Date()
                Diag.log("Flyover: folge jetzt der sichtbaren Karte (\(mapbox?.window == nil ? "bisherige nicht mehr im Fenster" : "bisherige verdeckt"))")
                attach(to: map)
                return
            }
            // Rückfall, falls einmal kein Kamera-Ereignis kommt (z. B. direkt nach dem Einhängen)
            syncCamera()
        }
    }

    /// Mapbox-Kamera übernehmen, wenn sie sich geändert hat
    private func syncCamera() {
        guard let s = mapbox?.mapView.mapboxMap?.cameraState else { return }
        let now = CameraKey(lat: s.center.latitude, lng: s.center.longitude, zoom: s.zoom, bearing: s.bearing,
                            pitch: s.pitch, top: Double(s.padding.top), bottom: Double(s.padding.bottom))
        guard now != lastCamera else { return }
        lastCamera = now
        apply(s, force: true)
    }

    private func apply(_ state: CameraState, force: Bool) {
        let size = mapView.bounds.size
        guard size.height > 1 else { return }
        lastApply = Date()

        let center = state.center
        // Meter je Punkt in Bildmitte (Mapbox: 512 Punkte Weltbreite bei Zoom 0)
        let metersPerPoint = 40_075_016.686 * cos(center.latitude * .pi / 180) / (512 * pow(2, state.zoom))
        var target = center
        // Die Mapbox-Kamera setzt ihre Mitte in den Bereich innerhalb des Randes (z. B. Standort weiter unten);
        // MapKit zentriert auf die Bildmitte – also um den halben Randunterschied nach vorne verschieben.
        let dy = Double(state.padding.top - state.padding.bottom) / 2
        if abs(dy) > 1 { target = Self.offset(center, bearing: state.bearing, meters: dy * metersPerPoint) }
        // Flach (Vorschau, Übersicht, 2D): genau den Punkt nehmen, den Mapbox in Bildmitte zeigt – das deckt auch den
        // seitlichen Rand fürs Fenster links ab. So folgt Flyover auch der Vorschau samt Verschieben und Zoomen (23.12.).
        if state.pitch < 5, let mb = mapbox?.mapView, mb.bounds.width > 1 {
            let mid = mb.mapboxMap.coordinate(for: CGPoint(x: mb.bounds.midX, y: mb.bounds.midY))
            if CLLocationCoordinate2DIsValid(mid) { target = mid }
        }

        let pitch = CGFloat(min(max(state.pitch, 0), 75))
        let base = Self.distance(zoom: state.zoom, latitude: center.latitude, height: Double(size.height))
        let distance = min(max(base * scaleFactor, 80), 3_000_000)
        let camera = MKMapCamera(lookingAtCenter: target, fromDistance: distance, pitch: pitch, heading: state.bearing)
        mapView.setCamera(camera, animated: false)
        // Maßstab wie Mapbox: 50 m quer zur Blickrichtung messen und den Faktor für die NÄCHSTEN Bilder sanft nachführen.
        // Vorher wurde im selben Bild ein zweites Mal gesetzt – MapKit ändert mit dem Abstand selbst die Neigung, der
        // gemessene Maßstab sprang mit, und Bild für Bild kämpften beide Werte gegeneinander: Flackern wie ein
        // Stroboskop (25.12.). Jetzt eine Kamera je Bild, der Faktor wandert über einige Bilder zum richtigen Wert.
        let a = mapView.convert(target, toPointTo: mapView)
        let b = mapView.convert(Self.offset(target, bearing: state.bearing + 90, meters: 50), toPointTo: mapView)
        let points = hypot(b.x - a.x, b.y - a.y)
        if points.isFinite, points > 5 {
            let ratio = min(max(Double(points) * metersPerPoint / 50, 0.5), 2)   // > 1: MapKit zu nah
            if abs(ratio - 1) > 0.02 { scaleFactor = min(max(scaleFactor * (1 + 0.15 * (ratio - 1)), 0.5), 2) }
        }
        updateElevationShift()
        alignPuck(camera: camera, size: size)
        cameraHeading = state.bearing
        updateArrow()
        updateTopLayer()
    }

    /// Versatz zwischen `convert` und dem, was Flyover wirklich zeigt. `convert` rechnet auf Meereshöhe ohne 3D-Gelände –
    /// Route und Pfeil lagen darum neben der Straße, am 23.12. sogar über 100 pt mitten in den Gärten. Die Schätzung
    /// über die Bildmitte (22.12.) traf das nicht. Jetzt gemessen: MapKit setzt den (unsichtbaren) Standortpunkt selbst
    /// genau dorthin, wo der Standort im Bild liegt – der Unterschied zu `convert` gilt in der Nähe für alle Punkte.
    private var elevationShift = CGPoint.zero
    private var shiftLoggedAt = Date.distantPast
    /// Maßstabsfaktor auf den Formel-Abstand, über mehrere Bilder geglättet (siehe apply)
    private var scaleFactor = 1.0
    private func updateElevationShift() {
        // Flach stimmt `convert`; der Standortpunkt kann dann (Vorschau, Übersicht) auch weit außerhalb liegen
        guard mapView.camera.pitch >= 10 else { elevationShift = .zero; return }
        // Keine gültige Messung (Punkt außerhalb, noch nicht gezeichnet): letzten Wert behalten statt auf 0 zu springen
        guard let view = mapView.view(for: mapView.userLocation), let parent = view.superview,
              let coord = mapView.userLocation.location?.coordinate else { return }
        let shown = parent.convert(view.center, to: mapView)
        let computed = mapView.convert(coord, toPointTo: mapView)
        guard shown.x.isFinite, shown.y.isFinite, computed.x.isFinite, computed.y.isFinite,
              mapView.bounds.insetBy(dx: -40, dy: -40).contains(shown) else { return }
        let shift = CGPoint(x: shown.x - computed.x, y: shown.y - computed.y)
        // Unplausibel groß: nicht übernehmen
        guard hypot(shift.x, shift.y) < 400 else { return }
        // Geglättet: der Standortpunkt hinkt der Kamera ein Bild hinterher – voll übernommen sprang der Versatz Bild für
        // Bild hin und her (Flackern, 25.12.). So wandert er ruhig zum gemessenen Wert.
        let k: CGFloat = 0.15
        elevationShift = CGPoint(x: elevationShift.x + k * (shift.x - elevationShift.x),
                                 y: elevationShift.y + k * (shift.y - elevationShift.y))
        if Date().timeIntervalSince(shiftLoggedAt) > 60, hypot(shift.x, shift.y) > 3 {
            shiftLoggedAt = Date()
            Diag.log("Flyover: Versatz \(Int(shift.x))/\(Int(shift.y)) pt ausgeglichen (am Standortpunkt von MapKit gemessen, Neigung \(Int(mapView.camera.pitch))°)")
        }
    }

    /// Bildpunkt eines Bodenpunkts, wie Flyover ihn wirklich zeigt (mit Höhenversatz)
    private func project(_ c: CLLocationCoordinate2D, to view: UIView) -> CGPoint {
        let p = mapView.convert(c, toPointTo: view)
        return CGPoint(x: p.x + elevationShift.x, y: p.y + elevationShift.y)
    }

    /// MapKit-Kameraabstand, bei dem der Maßstab in Bildmitte etwa dem einer Mapbox-Karte mit diesem Zoom entspricht
    /// (auch für die Dashboard-Karte, damit sie bei Flyover genauso nah ist wie die große Karte)
    static func distance(zoom: Double, latitude: Double, height: Double) -> CLLocationDistance {
        let metersPerPoint = 40_075_016.686 * cos(latitude * .pi / 180) / (512 * pow(2, zoom))
        // Obergrenze hoch genug für die Übersicht langer Routen – bei 80 km fehlte das Ziel (23.12.)
        return min(max(1.5 * height * metersPerPoint * 1.2, 80), 3_000_000)
    }

    /// Den Standortpfeil genau dorthin legen, wo Mapbox ihn zeigt – Maßstab und Rand der beiden Karten
    /// stimmen nie ganz überein. Nie tiefer als knapp über dem Straßennamen am unteren Rand.
    /// Abstand vom unteren Rand, den das Straßenschild belegt (plus halbe Pfeilhöhe)
    static let roadLabelClearance: CGFloat = 130

    private func alignPuck(camera: MKMapCamera, size: CGSize) {
        guard let mapboxMap = mapbox?.mapView.mapboxMap, let coord = puck?.coordinate else { return }
        // Unten liegt das Straßenschild (Straßenname); darunter darf der Pfeil nie rutschen – in 2D wie in 3D.
        let labelZone = size.height - Self.roadLabelClearance
        // In 3D nur eingreifen, wenn der Pfeil sonst unter dem Straßenschild oder aus dem Bild landet (nah
        // herangezoomt hält MapKit einen größeren Mindestabstand als Mapbox – der Pfeil rutscht nach unten).
        if camera.pitch >= 10 {
            let p = project(coord, to: mapView)
            let visible = p.x.isFinite && p.y.isFinite && p.x > 20 && p.x < size.width - 20 && p.y > 40 && p.y < labelZone
            if visible { return }
        }
        let target = mapboxMap.point(for: coord)
        guard target.x >= 0, target.y >= 0, target.x <= size.width, target.y <= size.height else { return }
        let wanted = CGPoint(x: target.x, y: min(target.y, labelZone))
        let now = project(coord, to: mapView)
        let dx = now.x - wanted.x, dy = now.y - wanted.y
        guard abs(dx) > 1.5 || abs(dy) > 1.5, now.x.isFinite, now.y.isFinite else { return }
        let newCenter = mapView.convert(CGPoint(x: size.width / 2 + dx, y: size.height / 2 + dy), toCoordinateFrom: mapView)
        guard CLLocationCoordinate2DIsValid(newCenter) else { return }
        let fixed = MKMapCamera(lookingAtCenter: newCenter, fromDistance: camera.centerCoordinateDistance,
                                pitch: camera.pitch, heading: camera.heading)
        mapView.setCamera(fixed, animated: false)
    }

    /// Route und Pfeil in der eigenen Ebene an die aktuelle Kamera anpassen
    private func updateTopLayer() {
        guard routeView.bounds.width > 1 else { return }
        updateRoutePath()
        updateArrowLayer()
    }

    /// Routenlinie neu projizieren – nur wenn sich die Kamera bewegt hat, und nur der Teil in Sichtweite
    private func updateRoutePath() {
        let cam = mapView.camera
        // Bodenpunkt unter der Kamera; was dahinter liegt, ist nicht sichtbar und würde falsch projiziert
        let pitchRad = Double(cam.pitch) * .pi / 180
        let back = cam.centerCoordinateDistance * sin(pitchRad)
        let height = cam.centerCoordinateDistance * cos(pitchRad)
        let ground = Self.offset(cam.centerCoordinate, bearing: cam.heading, meters: -back)
        let h = cam.heading * .pi / 180
        let cosLat = cos(ground.latitude * .pi / 180)
        let reach = max(3_000, cam.centerCoordinateDistance * 6)
        func local(_ c: CLLocationCoordinate2D) -> (ahead: Double, dist: Double) {
            let dy = (c.latitude - ground.latitude) * 111_320
            let dx = (c.longitude - ground.longitude) * 111_320 * cosLat
            return (dy * cos(h) + dx * sin(h), (dx * dx + dy * dy).squareRoot())
        }

        // Punkte projizieren (nil = nicht sichtbar bzw. hinter der Kamera). Entlang der Route höchstens bis
        // zur doppelten Sichtweite – weiter hinten liegende Punkte sind nie im Bild, kosteten aber bei langen
        // Strecken jedes Bild Tausende Umrechnungen
        let limit = reach * 2 + 600
        var along = 0.0
        var visible = mainLine.count
        for i in 1..<max(1, mainLine.count) {
            along += mainLine[i - 1].distance(to: mainLine[i])
            if along > limit { visible = i + 1; break }
        }
        let points: [CGPoint?] = mainLine.prefix(visible).map { c in
            let l = local(c)
            // Vor der Kamera = Winkel zur Blickrichtung unter 90° (Blick um `pitch` aus der Senkrechten geneigt).
            // Vorher galt „vor dem Bodenpunkt unter der Kamera“ – in 2D (senkrecht) fiel so die untere Bildhälfte weg.
            let inFront = l.ahead * sin(pitchRad) + height * cos(pitchRad)
            guard inFront > 0.05 * (l.dist * l.dist + height * height).squareRoot(), l.dist < reach else { return nil }
            let p = project(c, to: routeView)
            guard p.x.isFinite, p.y.isFinite, abs(p.x) < 10_000, abs(p.y) < 10_000 else { return nil }
            return p
        }
        let path = UIBezierPath()
        var traffic: [CongestionLevel: UIBezierPath] = [:]
        var lastBase = -2
        var lastTraffic: [CongestionLevel: Int] = [:]
        for i in 0..<max(0, points.count - 1) {
            guard let a = points[i], let b = points[i + 1] else { continue }
            if lastBase != i - 1 { path.move(to: a) }
            path.addLine(to: b)
            lastBase = i
            let level = i < mainLevels.count ? mainLevels[i] : .unknown
            guard level == .moderate || level == .heavy || level == .severe else { continue }
            let t = traffic[level] ?? UIBezierPath()
            if lastTraffic[level] != i - 1 { t.move(to: a) }
            t.addLine(to: b)
            traffic[level] = t
            lastTraffic[level] = i
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        casingLayer.path = path.cgPath
        lineLayer.path = path.cgPath
        for (level, layer) in trafficLayers { layer.path = traffic[level]?.cgPath }
        CATransaction.commit()
    }

    /// Standortpfeil (folgt dem weich animierten Mapbox-Pfeil)
    private func updateArrowLayer() {
        guard routeView.bounds.width > 1 else { return }
        let cam = mapView.camera
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let raw = mapView.userLocation.location ?? AppModel.shared.location.lastLocation
        if let coordinate = puck?.coordinate ?? raw?.coordinate {
            let p = project(coordinate, to: routeView)
            arrowLayer.isHidden = !(p.x.isFinite && p.y.isFinite)
            arrowLayer.position = p
            let rawCourse = raw.map { $0.course >= 0 ? $0.course : cameraHeading } ?? cameraHeading
            let course = puck?.bearing ?? rawCourse
            // Pfeil liegt flach auf der Straße (wie bei Apple Karten): erst in Fahrtrichtung drehen,
            // dann um die Kameraneigung nach hinten kippen – sonst „steht“ er aufrecht im 3D-Bild
            let tilt = CGFloat(min(max(Double(cam.pitch), 0), 75) * .pi / 180)
            // etwas größer, damit er gekippt nicht zu schmal wirkt
            var t = CATransform3DMakeScale(1 + 0.5 * sin(tilt), 1 + 0.5 * sin(tilt), 1)
            t = CATransform3DConcat(t, CATransform3DMakeRotation(CGFloat((course - cameraHeading) * .pi / 180), 0, 0, 1))
            t = CATransform3DConcat(t, CATransform3DMakeRotation(tilt, 1, 0, 0))
            var perspective = CATransform3DIdentity
            perspective.m34 = -1 / 500
            arrowLayer.transform = CATransform3DConcat(t, perspective)
        } else {
            arrowLayer.isHidden = true
        }
        CATransaction.commit()
    }

    /// Punkte so einfügen, dass kein Abstand größer als `step` Meter ist
    private static func densify(_ coords: [CLLocationCoordinate2D], levels: [CongestionLevel],
                                step: Double = 25) -> (coords: [CLLocationCoordinate2D], levels: [CongestionLevel]) {
        guard coords.count > 1 else { return (coords, levels) }
        var out: [CLLocationCoordinate2D] = [coords[0]]
        var outLevels: [CongestionLevel] = []
        for (i, (a, b)) in zip(coords, coords.dropFirst()).enumerated() {
            let level = i < levels.count ? levels[i] : .unknown
            let n = Int(a.distance(to: b) / step)
            if n > 1 {
                for k in 1..<n {
                    let t = Double(k) / Double(n)
                    out.append(CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                                      longitude: a.longitude + (b.longitude - a.longitude) * t))
                    outLevels.append(level)
                }
            }
            out.append(b)
            outLevels.append(level)
        }
        outLevels.append(.unknown)
        return (out, outLevels)
    }

    static func trafficColor(_ level: CongestionLevel) -> UIColor {
        switch level {
        case .moderate: UIColor(red: 1.00, green: 0.62, blue: 0.04, alpha: 1)   // zäh
        case .heavy: UIColor(red: 1.00, green: 0.27, blue: 0.23, alpha: 1)      // stockend
        case .severe: UIColor(red: 0.69, green: 0.00, blue: 0.13, alpha: 1)     // Stau
        default: UIColor(red: 0.20, green: 0.55, blue: 1.0, alpha: 1)
        }
    }

    /// Routenpunkte mit Verkehrslage je Abschnitt (aus den Etappen; wie Mapbox es für seine Linie macht)
    private static func traffic(_ route: Route) -> (coords: [CLLocationCoordinate2D], levels: [CongestionLevel])? {
        var coords: [CLLocationCoordinate2D] = []
        var levels: [CongestionLevel] = []
        for leg in route.legs {
            // Der letzte Punkt eines Schritts ist der erste des nächsten – nur einmal nehmen
            let legCoords: [CLLocationCoordinate2D] = leg.steps.enumerated().reduce([]) { all, step in
                let c = step.element.shape?.coordinates ?? []
                return step.offset == 0 ? c : all + c.dropFirst()
            }
            guard legCoords.count > 1 else { continue }
            var legLevels: [CongestionLevel]
            if let numeric = leg.segmentNumericCongestionLevels, numeric.count == legCoords.count - 1 {
                legLevels = numeric.map { value in
                    guard let value else { return .unknown }
                    switch value {
                    case ..<40: return .low
                    case 40..<60: return .moderate
                    case 60..<80: return .heavy
                    default: return .severe
                    }
                }
            } else if let named = leg.segmentCongestionLevels, named.count == legCoords.count - 1 {
                legLevels = named
            } else {
                legLevels = Array(repeating: .unknown, count: legCoords.count - 1)
            }
            legLevels.append(.unknown)
            if let last = coords.last, last.distance(to: legCoords[0]) < 1 {
                coords.removeLast()
                levels.removeLast()
            }
            coords += legCoords
            levels += legLevels
        }
        return coords.count > 1 ? (coords, levels) : nil
    }

    private static func offset(_ c: CLLocationCoordinate2D, bearing: Double, meters: Double) -> CLLocationCoordinate2D {
        let b = bearing * .pi / 180
        let dLat = meters * cos(b) / 111_320
        let dLon = meters * sin(b) / (111_320 * max(cos(c.latitude * .pi / 180), 0.01))
        return CLLocationCoordinate2D(latitude: c.latitude + dLat, longitude: c.longitude + dLon)
    }

    // MARK: Route

    private func observeRoutes() {
        let core = navigationProvider.mapboxNavigation
        core.tripSession().navigationRoutes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] routes in
                self?.activeRoutes = routes
                self?.redrawRoutes()
            }
            .store(in: &subscriptions)
        // Befahrener Teil verschwindet: prüft alle 2 s, schneidet aber nur alle ~300 m ab (siehe redrawRoutes)
        core.navigation().routeProgress
            .compactMap { $0?.routeProgress }
            .throttle(for: .seconds(2), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in self?.redrawRoutes() }
            .store(in: &subscriptions)
    }

    func showPreview(_ routes: NavigationRoutes?, padding: UIEdgeInsets = .zero) {
        previewRoutes = routes
        if routes == nil { lastCamera = nil }   // danach wieder der Mapbox-Kamera folgen
        redrawRoutes()
        // Die Vorschau folgt jetzt der Mapbox-Kamera (Bildmitte genau übernommen, Maßstab gemessen): Vorher rahmte
        // Flyover selbst ein – das Ziel fehlte, und Verschieben/Zoomen in der Vorschau ging nicht (23.12.)
        lastCamera = nil
        updateTopLayer()
    }

    /// Was gerade gezeichnet ist – neu gezeichnet wird nur, wenn sich daran etwas ändert
    private var drawnRouteKey: String?
    private var trimIndex = 0
    private var trimmedAt: CLLocation?

    /// Zeichnet die Route nur bei echten Änderungen neu (neue Route, Vorschau, alle ~300 m Fortschritt).
    ///
    /// Vorher wurde die Linie alle 2–3 s gelöscht und neu gezeichnet. Nah herangezoomt rechnet MapKit dafür
    /// viele Kacheln neu und war vor dem nächsten Löschen nicht fertig – die Linie verschwand.
    /// Neue Linien kommen jetzt dazu, bevor die alten entfernt werden, damit nie eine Lücke entsteht.
    private func redrawRoutes() {
        guard let routes = activeRoutes ?? previewRoutes,
              let shape = routes.mainRoute.route.shape?.coordinates, shape.count > 1 else {
            if !routeOverlays.isEmpty { mapView.removeOverlays(routeOverlays); routeOverlays = [] }
            mainLine = []
            mainLevels = []
            updateTopLayer()
            drawnRouteKey = nil
            trimIndex = 0
            trimmedAt = nil
            return
        }
        let navigating = activeRoutes != nil
        // Verkehrslage je Abschnitt; ändert sich mit der Routenaktualisierung (alle ~2 Min.)
        let withTraffic = Self.traffic(routes.mainRoute.route)
        let main = (withTraffic?.coords.count ?? 0) > 1 ? withTraffic!.coords : shape   // nie leer
        let levels = (withTraffic?.coords.count ?? 0) > 1 ? withTraffic!.levels : Array(repeating: CongestionLevel.unknown, count: main.count)
        var hasher = Hasher()
        levels.forEach { hasher.combine($0.rawValue) }
        let identity = "\(navigating)-\(main.count)-\(main.first!.latitude)-\(main.last!.latitude)-\(routes.alternativeRoutes.count)-\(hasher.finalize())"
        if !(drawnRouteKey?.hasPrefix(identity + "#") ?? false) {
            trimIndex = 0
            trimmedAt = nil
        }

        // Befahrenen Teil abschneiden – aber höchstens alle 300 m, nie rückwärts
        if navigating, let me = AppModel.shared.location.lastLocation {
            let moved = trimmedAt.map { me.distance(from: $0) } ?? .greatestFiniteMagnitude
            if moved > 300 {
                trimIndex = Self.nearestIndex(main, to: me.coordinate, from: trimIndex)
                trimmedAt = me
            }
        }
        let key = identity + "#\(trimIndex)"
        guard key != drawnRouteKey else { return }
        drawnRouteKey = key

        var overlays: [MKOverlay] = []
        if !navigating {
            for alt in routes.alternativeRoutes {
                guard let coords = alt.route.shape?.coordinates, coords.count > 1 else { continue }
                overlays += Self.styled(coords, color: UIColor(white: 0.75, alpha: 1), width: 7, casing: 11)
            }
        }
        // Hauptroute in der eigenen Ebene (über Bäumen und Gebäuden), Alternativen bleiben Kartenlinien
        let start = min(trimIndex, main.count - 2)
        (mainLine, mainLevels) = Self.densify(Array(main[start...]), levels: Array(levels[start...]))
        updateTopLayer()

        let old = routeOverlays
        routeOverlays = overlays
        for o in overlays { mapView.addOverlay(o, level: .aboveRoads) }
        mapView.removeOverlays(old)
    }

    /// Nächster Routenpunkt zur Position, nur vorwärts ab `from` gesucht (springt nie zurück)
    private static func nearestIndex(_ coords: [CLLocationCoordinate2D], to me: CLLocationCoordinate2D, from: Int) -> Int {
        let here = CLLocation(latitude: me.latitude, longitude: me.longitude)
        var best = from
        var bestDistance = CLLocationDistance.greatestFiniteMagnitude
        for i in from..<coords.count {
            let d = here.distance(from: CLLocation(latitude: coords[i].latitude, longitude: coords[i].longitude))
            if d < bestDistance { bestDistance = d; best = i }
        }
        // Einen Punkt zurück, damit die Linie sicher bis unter den Pfeil reicht
        return max(from, best - 1)
    }

    private static func styled(_ coords: [CLLocationCoordinate2D], color: UIColor, width: CGFloat, casing: CGFloat) -> [MKOverlay] {
        var c = coords
        let outline = StyledPolyline(coordinates: &c, count: c.count)
        outline.color = UIColor(red: 0.02, green: 0.04, blue: 0.07, alpha: 0.92)
        outline.width = casing
        let line = StyledPolyline(coordinates: &c, count: c.count)
        line.color = color
        line.width = width
        return [outline, line]
    }

    // MARK: Freunde und Treffpunkte

    private var friendRoutesKey = ""

    func refreshFriends() {
        // Neu hinzugekommene Mapbox-Ebenen (Routenlinie, Gebäude) ebenfalls nicht zeichnen
        for entry in suppressed { if let map = entry.map { HiddenMapboxRendering.refresh(map) } }
        let model = AppModel.shared
        let show = friendsVisible()

        // Routen der Freunde nur neu zeichnen, wenn sie sich geändert haben (sonst verschwinden sie beim Zoomen)
        let riding = Passengers.shared.riding
        let routes = show ? model.routes.friendRoutes.values.filter { $0.coordinates.count > 1 && !riding.contains($0.friendId) }.sorted { $0.friendId.uuidString < $1.friendId.uuidString } : []
        // Hinter dem Freund abgeschnitten, auf meiner Route grün (über meiner Linie); neu zeichnen, sobald sich ein Stück
        // ändert oder der Freund ~100 m weiter ist
        let pieces = FriendRouteRuns.pieces(routes)
        let key = pieces.map {
            "\($0.id)-\($0.coordinates.count)-\($0.shared)-\(Int(($0.coordinates[0].latitude * 1000).rounded()))-\(Int(($0.coordinates[0].longitude * 1000).rounded()))"
        }.joined(separator: "|")
        if key != friendRoutesKey {
            friendRoutesKey = key
            let old = friendOverlays
            friendOverlays = []
            for piece in pieces {
                let styled = Self.styled(piece.coordinates, color: piece.uiColor, width: piece.shared ? 10 : 7, casing: piece.shared ? 14 : 11)
                friendOverlays += styled
                if piece.shared { for o in styled { mapView.addOverlay(o, level: .aboveRoads) } }
                else { for o in styled.reversed() { mapView.insertOverlay(o, at: 0, level: .aboveRoads) } }
            }
            mapView.removeOverlays(old)
        }

        var wanted: [String: (coordinate: CLLocationCoordinate2D, kind: MapPin.Kind)] = [:]
        if show {
            for item in model.friendsOnMap {
                wanted["friend-\(item.friend.friendId)"] = (item.position.coordinate, .friend(item))
            }
        }
        for meetup in model.meetups.accepted {
            wanted["meetup-\(meetup.id)"] = (meetup.coordinate, .meetup(meetup.placeName))
        }

        // Pins abgleichen
        for (key, pin) in pins where wanted[key] == nil {
            mapView.removeAnnotation(pin)
            pins.removeValue(forKey: key)
        }
        for (key, value) in wanted {
            if let pin = pins[key] {
                pin.coordinate = value.coordinate
                pin.kind = value.kind
                (mapView.view(for: pin))?.image = pin.image()
            } else {
                let pin = MapPin(kind: value.kind)
                pin.coordinate = value.coordinate
                pins[key] = pin
                mapView.addAnnotation(pin)
            }
        }
    }

    // MARK: Standortpfeil

    private func updateArrow() {
        guard let arrow = userArrow else { return }
        let course = mapView.userLocation.location?.course ?? -1
        guard course >= 0 else { arrow.transform = .identity; return }
        arrow.transform = CGAffineTransform(rotationAngle: CGFloat((course - cameraHeading) * .pi / 180))
    }

    static let arrowImage: UIImage = {
        let size = CGSize(width: 52, height: 52)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let c = ctx.cgContext
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 26, y: 4))
            path.addLine(to: CGPoint(x: 44, y: 46))
            path.addLine(to: CGPoint(x: 26, y: 37))
            path.addLine(to: CGPoint(x: 8, y: 46))
            path.close()
            c.setShadow(offset: .zero, blur: 6, color: UIColor.black.withAlphaComponent(0.5).cgColor)
            UIColor.white.setStroke()
            UIColor(red: 0.20, green: 0.55, blue: 1.0, alpha: 1).setFill()
            path.lineWidth = 4
            path.lineJoinStyle = .round
            path.fill()
            path.stroke()
        }
    }()

    // MARK: MKMapViewDelegate

    nonisolated func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        guard let line = overlay as? StyledPolyline else { return MKOverlayRenderer(overlay: overlay) }
        let renderer = MKPolylineRenderer(polyline: line)
        renderer.strokeColor = line.color
        renderer.lineWidth = line.width
        renderer.lineCap = .round
        renderer.lineJoin = .round
        return renderer
    }

    nonisolated func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        MainActor.assumeIsolated {
            if annotation is MKUserLocation {
                let id = "me"
                let view = mapView.dequeueReusableAnnotationView(withIdentifier: id) ?? MKAnnotationView(annotation: annotation, reuseIdentifier: id)
                view.annotation = annotation
                view.canShowCallout = false
                // Unsichtbar: der Pfeil liegt in der eigenen Ebene über der Route (siehe updateTopLayer)
                view.subviews.forEach { $0.removeFromSuperview() }
                view.frame = .zero
                view.image = nil
                userArrow = nil
                return view
            }
            guard let pin = annotation as? MapPin else { return nil }
            let id = "pin"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: id) ?? MKAnnotationView(annotation: pin, reuseIdentifier: id)
            view.annotation = pin
            view.canShowCallout = false
            view.image = pin.image()
            view.centerOffset = CGPoint(x: 0, y: -(view.image?.size.height ?? 0) / 2)
            view.displayPriority = .required
            return view
        }
    }

    nonisolated func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
        MainActor.assumeIsolated { updateTopLayer() }
    }
}

/// Linie mit Farbe und Breite (zum Zeichnen mit Umrandung braucht jede Route zwei davon)
final class StyledPolyline: MKPolyline {
    var color = UIColor.systemBlue
    var width: CGFloat = 8
}

/// Freund oder Treffpunkt auf der Karte
final class MapPin: MKPointAnnotation {
    enum Kind {
        case friend(AppModel.FriendOnMap)
        case meetup(String)
    }

    var kind: Kind

    init(kind: Kind) {
        self.kind = kind
        super.init()
    }

    @MainActor
    func image() -> UIImage {
        switch kind {
        case .friend(let item):
            let stale = item.position.age > 5 * 60
            let photo = AppModel.shared.avatars.image(for: item.friend.friendId)
            let avatar = AvatarRenderer.image(
                initials: item.friend.initials,
                color: FriendPalette.uiColor(for: item.friend.friendId),
                faded: stale, photo: photo)
            return Self.compose(avatar: avatar, text: "\(item.friend.displayName) · \(Format.age(item.position.age))")
        case .meetup(let name):
            return Self.compose(avatar: AvatarRenderer.meetupPin(), text: name)
        }
    }

    /// Symbol mit Namensschild darunter
    @MainActor
    private static func compose(avatar: UIImage, text: String) -> UIImage {
        let font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let pill = CGSize(width: textSize.width + 16, height: textSize.height + 6)
        let size = CGSize(width: max(avatar.size.width, pill.width), height: avatar.size.height + 2 + pill.height)
        return UIGraphicsImageRenderer(size: size).image { _ in
            avatar.draw(at: CGPoint(x: (size.width - avatar.size.width) / 2, y: 0))
            let rect = CGRect(x: (size.width - pill.width) / 2, y: avatar.size.height + 2, width: pill.width, height: pill.height)
            UIColor(red: 0.024, green: 0.165, blue: 0.196, alpha: 0.9).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: pill.height / 2).fill()
            (text as NSString).draw(at: CGPoint(x: rect.minX + 8, y: rect.minY + 3), withAttributes: attrs)
        }
    }
}


/// Schaltet das Zeichnen einer verdeckten Mapbox-Karte ab (alle Stilebenen unsichtbar), ohne ihre Kamera
/// anzuhalten – die Flyover-Karte folgt ihr weiter. Übersteht Stilwechsel (Tag/Nacht, Kartenstil).
@MainActor
enum HiddenMapboxRendering {
    private final class State {
        var hidden: Set<String> = []
        var token: Cancelable?
    }
    private static var key: UInt8 = 0

    static func suppress(_ mapView: MapView) {
        guard objc_getAssociatedObject(mapView, &key) == nil, let map = mapView.mapboxMap else { return }
        let state = State()
        objc_setAssociatedObject(mapView, &key, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        state.token = map.onStyleLoaded.observe { [weak map, weak state] _ in
            guard let map, let state else { return }
            state.hidden = []
            hideAll(map, state)
        }
        if map.isStyleLoaded { hideAll(map, state) }
    }

    static func restore(_ mapView: MapView) {
        guard let state = objc_getAssociatedObject(mapView, &key) as? State else { return }
        state.token?.cancel()
        if let map = mapView.mapboxMap {
            for id in state.hidden where map.layerExists(withId: id) {
                try? map.setLayerProperty(for: id, property: "visibility", value: "visible")
            }
        }
        objc_setAssociatedObject(mapView, &key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// Erneut ausblenden (z. B. nachdem die Navigation eine neue Routenlinie hinzugefügt hat)
    static func refresh(_ mapView: MapView) {
        guard let state = objc_getAssociatedObject(mapView, &key) as? State, let map = mapView.mapboxMap,
              map.isStyleLoaded else { return }
        hideAll(map, state)
    }

    private static func hideAll(_ map: MapboxMap, _ state: State) {
        for info in map.allLayerIdentifiers {
            let current = map.layerProperty(for: info.id, property: "visibility").value as? String
            guard current != "none" else { continue }
            if (try? map.setLayerProperty(for: info.id, property: "visibility", value: "none")) != nil {
                state.hidden.insert(info.id)
            }
        }
    }
}
