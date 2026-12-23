import Foundation
import MapboxDirections

/// Vignetten und Maut auf der Route. Mapbox kennt in Europa keine Mautpreise – darum: Vignettenpflicht je Land (nur wenn
/// die Route dort Autobahn fährt, z. B. Österreich nur auf Autobahn/Schnellstraße) mit Link zum offiziellen Shop, dazu
/// die Kilometer auf mautpflichtigen Straßen in Ländern mit Streckenmaut. Wie Android TollInfo.
enum TollInfo {
    /// Länder mit Vignette (ISO 3166-1) → offizieller Shop
    static let vignetteShops: [String: String] = [
        "AT": "https://shop.asfinag.at",
        "CH": "https://via.admin.ch",
        "SI": "https://evinjeta.dars.si",
        "CZ": "https://edalnice.cz",
        "SK": "https://eznamka.sk",
        "HU": "https://ematrica.nemzetiutdij.hu",
        "RO": "https://www.erovinieta.ro",
        "BG": "https://web.bgtoll.bg",
    ]

    /// Ein Stück der Route: Land, Meter, Autobahn?, mautpflichtig?
    struct Piece { let country: String?; let meters: Double; let motorway: Bool; let toll: Bool }

    struct Summary: Equatable {
        /// Länder mit Vignettenpflicht in Fahrtreihenfolge
        let vignettes: [String]
        /// Meter auf mautpflichtigen Straßen (ohne Vignettenländer – dort ist die Autobahn mit der Vignette bezahlt)
        let tollMeters: Double
    }

    /// Reine Auswertung (getestet): Vignette ab 1 km Autobahn im Land, Maut ab 1 km
    static func summarize(_ pieces: [Piece]) -> Summary? {
        var motorway: [String: Double] = [:]
        var order: [String] = []
        var toll = 0.0
        for p in pieces {
            guard let c = p.country?.uppercased() else { if p.toll { toll += p.meters }; continue }
            if vignetteShops[c] != nil {
                if p.motorway { motorway[c, default: 0] += p.meters; if !order.contains(c) { order.append(c) } }
            } else if p.toll {
                toll += p.meters
            }
        }
        let vignettes = order.filter { (motorway[$0] ?? 0) >= 1000 }
        let tollMeters = toll >= 1000 ? toll : 0
        return vignettes.isEmpty && tollMeters == 0 ? nil : Summary(vignettes: vignettes, tollMeters: tollMeters)
    }

    static func summary(for route: Route) -> Summary? {
        var pieces: [Piece] = []
        for leg in route.legs {
            for (s, step) in leg.steps.enumerated() {
                let crossings = step.intersections ?? []
                guard !crossings.isEmpty else { continue }
                let share = step.distance / Double(crossings.count)
                for (i, x) in crossings.enumerated() {
                    let classes = x.outletRoadClasses ?? []
                    pieces.append(Piece(country: x.regionCode ?? leg.regionCode(atStepIndex: s, intersectionIndex: i),
                                        meters: share, motorway: classes.contains(.motorway), toll: classes.contains(.toll)))
                }
            }
        }
        return summarize(pieces)
    }

    static func countryName(_ code: String) -> String { Locale.current.localizedString(forRegionCode: code) ?? code }

    /// Ein Satz für die Routenvorschau: „Vignette nötig: Österreich, Schweiz · Maut auf 120 km“
    static func text(_ s: Summary) -> String {
        var parts: [String] = []
        if !s.vignettes.isEmpty {
            parts.append(String(localized: "Vignette nötig: \(s.vignettes.map(countryName).joined(separator: ", "))"))
        }
        if s.tollMeters > 0 { parts.append(String(localized: "Maut auf \(Int((s.tollMeters / 1000).rounded())) km")) }
        return parts.joined(separator: " · ")
    }
}
