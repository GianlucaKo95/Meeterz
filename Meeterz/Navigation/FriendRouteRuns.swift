import CoreLocation
import UIKit

/// Freundes-Routen für die Karten (08.12.): hinter dem Live-Standort des Freundes abgeschnitten und in Abschnitte
/// geteilt – wo seine Route auf meiner aktiven Route liegt, wird sie grün und liegt über meiner Linie.
enum FriendRouteRuns {
    struct Run {
        let coordinates: [CLLocationCoordinate2D]
        let shared: Bool
    }

    /// Ein Stück zum Zeichnen; gemeinsame Stücke kommen in `pieces` zuletzt (liegen oben)
    struct Piece: Identifiable {
        let id: String
        let friendId: UUID
        let coordinates: [CLLocationCoordinate2D]
        let shared: Bool
        var uiColor: UIColor { shared ? FriendRouteRuns.sharedColor : FriendPalette.routeUIColor(for: friendId) }
    }

    static let sharedColor = UIColor(red: 0.18, green: 0.85, blue: 0.35, alpha: 1)
    /// Abstand, bis zu dem ein Punkt der Freundes-Route als „auf meiner Route“ gilt
    static let tolerance = 30.0
    /// Kürzere gemeinsame Stücke (Kreuzungen, kurze Parallelen) bleiben in der Farbe des Freundes
    static let minShared = 150.0

    @MainActor private static var cachedGrid: (key: String, grid: Grid)?

    @MainActor static func pieces(_ routes: some Collection<FriendRoute>) -> [Piece] {
        let mine = myRouteGrid()
        let positions = Dictionary(AppModel.shared.friendsOnMapIncludingPassengers.map { ($0.friend.friendId, $0.position) },
                                   uniquingKeysWith: { a, _ in a })
        let all = routes.flatMap { route in
            let pos = positions[route.friendId].flatMap { $0.age < 10 * 60 ? $0.coordinate : nil }
            return runs(friend: route.coordinates, position: pos, mine: mine).enumerated().map {
                Piece(id: "\(route.friendId)-\($0.offset)", friendId: route.friendId, coordinates: $0.element.coordinates,
                      shared: $0.element.shared)
            }
        }
        return all.filter { !$0.shared } + all.filter(\.shared)
    }

    /// Raster meiner aktiven Route (nur während der Navigation), je Route einmal gebaut
    @MainActor private static func myRouteGrid() -> Grid? {
        guard AppModel.shared.navigation.isNavigating,
              let routes = navigationProvider.mapboxNavigation.tripSession().currentNavigationRoutes,
              let shape = routes.mainRoute.route.shape?.coordinates, shape.count > 1 else { return nil }
        let key = "\(routes.mainRoute.routeId)"
        if let cachedGrid, cachedGrid.key == key { return cachedGrid.grid }
        let grid = Grid(shape)
        cachedGrid = (key, grid)
        return grid
    }

    static func runs(friend: [CLLocationCoordinate2D], position: CLLocationCoordinate2D?, mine: Grid?) -> [Run] {
        let c = trimmed(friend, at: position)
        guard c.count > 1 else { return [] }
        guard let mine else { return [Run(coordinates: c, shared: false)] }
        let near = c.map { mine.distance(to: $0) < tolerance }
        var flags = (0..<c.count - 1).map { i in
            near[i] && near[i + 1]
                && (meters(c[i], c[i + 1]) < 100 || mine.distance(to: mid(c[i], c[i + 1])) < tolerance)
        }
        var i = 0
        while i < flags.count {
            guard flags[i] else { i += 1; continue }
            var j = i, length = 0.0
            while j < flags.count, flags[j] { length += meters(c[j], c[j + 1]); j += 1 }
            if length < minShared { for k in i..<j { flags[k] = false } }
            i = j
        }
        var out: [Run] = []
        var start = 0
        for k in 1...flags.count where k == flags.count || flags[k] != flags[start] {
            // Gemeinsam: genau auf meiner Linie zeichnen statt ein paar Meter daneben – sonst lag die grüne Linie
            // neben meiner Route, statt sie grün zu färben (21.12.)
            let piece = Array(c[start...k])
            out.append(Run(coordinates: flags[start] ? mine.slice(from: piece[0], to: piece[piece.count - 1]) : piece,
                           shared: flags[start]))
            start = k
        }
        return out
    }

    /// Route ab dem Standort des Freundes (Lot auf den nächsten Abschnitt); weiter als 500 m daneben: unverändert
    static func trimmed(_ c: [CLLocationCoordinate2D], at p: CLLocationCoordinate2D?) -> [CLLocationCoordinate2D] {
        guard let p, c.count > 1 else { return c }
        let f = Frame(p.latitude)
        let q = f.xy(p)
        var best = (i: 0, t: 0.0, d: Double.infinity)
        for i in 0..<c.count - 1 {
            let (t, d) = project(q, f.xy(c[i]), f.xy(c[i + 1]))
            if d < best.d { best = (i, t, d) }
        }
        guard best.d < 500 else { return c }
        let a = c[best.i], b = c[best.i + 1]
        let foot = CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * best.t,
                                          longitude: a.longitude + (b.longitude - a.longitude) * best.t)
        return [foot] + c[(best.i + 1)...]
    }

    // MARK: Geometrie (lokale Meter-Ebene, reicht für Abstände bis einige Kilometer)

    struct Frame {
        let mx: Double, my = 111_320.0
        init(_ lat: Double) { mx = 111_320 * cos(lat * .pi / 180) }
        func xy(_ c: CLLocationCoordinate2D) -> (x: Double, y: Double) { (c.longitude * mx, c.latitude * my) }
    }

    /// Lotfußpunkt-Anteil t (0…1) und Abstand von q zur Strecke a–b
    static func project(_ q: (x: Double, y: Double), _ a: (x: Double, y: Double), _ b: (x: Double, y: Double)) -> (Double, Double) {
        let dx = b.x - a.x, dy = b.y - a.y
        let l2 = dx * dx + dy * dy
        let t = l2 > 0 ? max(0, min(1, ((q.x - a.x) * dx + (q.y - a.y) * dy) / l2)) : 0
        return (t, hypot(q.x - (a.x + t * dx), q.y - (a.y + t * dy)))
    }

    static func meters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let f = Frame(a.latitude), p = f.xy(a), q = f.xy(b)
        return hypot(p.x - q.x, p.y - q.y)
    }

    private static func mid(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        .init(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2)
    }

    /// Meine Route in 50-m-Zellen: Abstandsfrage schaut nur in die Nachbarzellen
    struct Grid {
        private struct Cell: Hashable { let x: Int, y: Int }
        private let frame: Frame
        private let points: [(x: Double, y: Double)]
        private let shape: [CLLocationCoordinate2D]
        private var cells: [Cell: [Int]] = [:]
        private static let size = 50.0

        init(_ shape: [CLLocationCoordinate2D]) {
            let f = Frame(shape[0].latitude)
            frame = f
            self.shape = shape
            points = shape.map(f.xy)
            for i in 0..<max(0, points.count - 1) {
                let a = points[i], b = points[i + 1]
                let steps = max(1, Int(hypot(b.x - a.x, b.y - a.y) / (Self.size / 2)))
                for s in 0...steps {
                    let t = Double(s) / Double(steps)
                    let cell = Self.cell(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t)
                    if cells[cell]?.last != i { cells[cell, default: []].append(i) }
                }
            }
        }

        private static func cell(_ x: Double, _ y: Double) -> Cell { Cell(x: Int((x / size).rounded(.down)), y: Int((y / size).rounded(.down))) }

        func distance(to c: CLLocationCoordinate2D) -> Double { locate(c).d }

        /// Nächster Abschnitt i, Anteil t und Abstand (nur Nachbarzellen; nichts in der Nähe: d = ∞)
        private func locate(_ c: CLLocationCoordinate2D) -> (i: Int, t: Double, d: Double) {
            let q = frame.xy(c)
            let home = Self.cell(q.x, q.y)
            var best = (i: -1, t: 0.0, d: Double.infinity)
            for dx in -1...1 {
                for dy in -1...1 {
                    for i in cells[Cell(x: home.x + dx, y: home.y + dy)] ?? [] {
                        let (t, d) = FriendRouteRuns.project(q, points[i], points[i + 1])
                        if d < best.d { best = (i, t, d) }
                    }
                }
            }
            return best
        }

        private func foot(_ i: Int, _ t: Double) -> CLLocationCoordinate2D {
            let a = shape[i], b = shape[i + 1]
            return .init(latitude: a.latitude + (b.latitude - a.latitude) * t, longitude: a.longitude + (b.longitude - a.longitude) * t)
        }

        /// Das Stück meiner Route zwischen den Lotfußpunkten von a und b
        func slice(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> [CLLocationCoordinate2D] {
            var p = locate(a), q = locate(b)
            guard p.i >= 0, q.i >= 0 else { return [a, b] }
            let reversed = (q.i, q.t) < (p.i, p.t)
            if reversed { swap(&p, &q) }
            let inner = p.i < q.i ? Array(shape[(p.i + 1)...q.i]) : []
            let out = [foot(p.i, p.t)] + inner + [foot(q.i, q.t)]
            return reversed ? out.reversed() : out
        }
    }
}
