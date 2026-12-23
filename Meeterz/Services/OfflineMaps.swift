import Foundation
import CoreLocation
import MapboxMaps
import MapboxCommon
import MapboxNavigationCore
import Turf

/// Offline-Karten: Karte und Navigationsdaten aufs Gerät laden, damit Führung und Neuberechnung ohne Netz weiterlaufen.
/// – Umgebung von Zuhause und Arbeit (25 km) automatisch, nur über WLAN, höchstens alle 30 Tage
/// – Korridor der Route beim Start einer Autofahrt (Mobilfunk erlaubt: nur Kacheln entlang der Linie)
/// – von Hand: Umgebung des Standorts (50 km) in den Einstellungen
/// Alles liegt im gemeinsamen TileStore, den Mapbox-Karte und Navigation ohnehin nutzen. Wie Android OfflineMaps.
@MainActor @Observable
final class OfflineMaps {
    static let shared = OfflineMaps()

    struct Region: Identifiable { let id: String; let bytes: UInt64; let complete: Bool }

    private(set) var regions: [Region] = []
    /// Laufende Ladevorgänge: Region → Fortschritt 0…1
    private(set) var loading: [String: Double] = [:]

    @ObservationIgnored private let offline = OfflineManager()
    @ObservationIgnored private var tasks: [String: Cancelable] = [:]
    @ObservationIgnored private let defaults = UserDefaults.standard

    private var styleURI: StyleURI {
        UserDefaults.standard.string(forKey: "map.style") == "classic" ? .standard : .standardSatellite
    }

    // MARK: Auslöser

    /// App-Start (nach dem Laden der Favoriten): Zuhause und Arbeit, wenn älter als 30 Tage oder verschoben
    func refreshFavorites() {
        for fav in AppModel.shared.favorites.items where fav.kind == .home || fav.kind == .work {
            let id = fav.kind == .home ? "home" : "work"
            let c = fav.place.coordinate
            let stamp = "\(id)|\(String(format: "%.3f,%.3f", c.latitude, c.longitude))"
            if defaults.string(forKey: "offline.\(id)") == stamp,
               let at = defaults.object(forKey: "offline.\(id).at") as? Date, Date().timeIntervalSince(at) < 30 * 86_400 { continue }
            load(id: id, geometry: .polygon(Self.circle(c, radius: 25_000)), maxZoom: 14, wifiOnly: true) { [weak self] ok in
                guard ok else { return }
                self?.defaults.set(stamp, forKey: "offline.\(id)")
                self?.defaults.set(Date(), forKey: "offline.\(id).at")
            }
        }
    }

    /// Start einer Autofahrt: Kacheln entlang der Route (Strecken ab 5 km)
    func route(_ shape: LineString?) {
        guard let shape, shape.coordinates.count > 1, (shape.distance() ?? 0) > 5_000 else { return }
        load(id: "route", geometry: .lineString(shape), maxZoom: 16, wifiOnly: false)
    }

    /// Einstellungen: Umgebung des Standorts
    func loadAround(_ c: CLLocationCoordinate2D) {
        load(id: "area-\(Int(Date().timeIntervalSince1970))", geometry: .polygon(Self.circle(c, radius: 50_000)), maxZoom: 14, wifiOnly: false)
    }

    func remove(_ id: String) {
        tasks[id]?.cancel()
        TileStore.default.removeTileRegion(forId: id)
        if id == "home" || id == "work" { defaults.removeObject(forKey: "offline.\(id)") }
        refresh()
    }

    func refresh() {
        TileStore.default.allTileRegions { result in
            let list = ((try? result.get()) ?? []).map {
                Region(id: $0.id, bytes: $0.completedResourceSize, complete: $0.completedResourceCount >= $0.requiredResourceCount)
            }
            Task { @MainActor in self.regions = list.sorted { $0.id < $1.id } }
        }
    }

    // MARK: Laden

    private func load(id: String, geometry: Turf.Geometry, maxZoom: UInt8, wifiOnly: Bool, done: ((Bool) -> Void)? = nil) {
        tasks[id]?.cancel()
        let style = styleURI
        // Stil (Schriften, Symbole) einmal; Kacheln: Kartenstil bis maxZoom und Navigationsdaten
        if let packOptions = StylePackLoadOptions(glyphsRasterizationMode: .ideographsRasterizedLocally, metadata: nil, acceptExpired: true) {
            _ = offline.loadStylePack(for: style, loadOptions: packOptions) { _ in }
        }
        let mapTiles = offline.createTilesetDescriptor(for: TilesetDescriptorOptions(styleURI: style, zoomRange: 0...maxZoom, tilesets: nil))
        let navTiles = navigationProvider.getLatestNavigationTilesetDescriptor()
        guard let options = TileRegionLoadOptions(geometry: geometry, descriptors: [mapTiles, navTiles], metadata: nil,
                                                  acceptExpired: true,
                                                  networkRestriction: wifiOnly ? .disallowExpensive : .none) else { return }
        loading[id] = 0
        let started = Date()
        tasks[id] = TileStore.default.loadTileRegion(forId: id, loadOptions: options, progress: { p in
            let share = p.requiredResourceCount > 0 ? Double(p.completedResourceCount) / Double(p.requiredResourceCount) : 0
            Task { @MainActor in if self.loading[id] != nil { self.loading[id] = share } }
        }, completion: { result in
            Task { @MainActor in
                self.loading[id] = nil
                self.tasks[id] = nil
                switch result {
                case .success(let region):
                    Diag.log("Offline-Karte \(id): \(region.completedResourceSize / 1_000_000) MB in \(Int(Date().timeIntervalSince(started))) s")
                    done?(true)
                case .failure(let error):
                    Diag.log("Offline-Karte \(id) nicht geladen: \(error.localizedDescription)")
                    done?(false)
                }
                self.refresh()
            }
        })
    }

    /// Kreis als Vieleck (32 Ecken)
    static func circle(_ c: CLLocationCoordinate2D, radius: Double) -> Polygon {
        let lat = c.latitude * .pi / 180
        var ring = (0..<32).map { i -> CLLocationCoordinate2D in
            let a = Double(i) / 32 * 2 * .pi
            return CLLocationCoordinate2D(latitude: c.latitude + radius * cos(a) / 111_320,
                                          longitude: c.longitude + radius * sin(a) / (111_320 * cos(lat)))
        }
        ring.append(ring[0])
        return Polygon([ring])
    }

    static func title(_ id: String) -> String {
        switch id {
        case "home": String(localized: "Umgebung Zuhause")
        case "work": String(localized: "Umgebung Arbeit")
        case "route": String(localized: "Letzte Route")
        default: String(localized: "Umgebung (50 km)")
        }
    }
}
