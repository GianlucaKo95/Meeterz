import CarPlay
import ObjectiveC

/// Ein Weg für alle Entfernungen/Zeiten in CarPlay. Mapbox setzt Ankunftskarte und Abbiegekarte jede Sekunde selbst –
/// mit eigener Rundung und ohne Akku. Wir haben danach mit unserer überschrieben: die Zahlen sprangen ständig
/// (9,7 km ↔ 10 km, Akku an/aus, 01.12.). Jetzt wird jede Aktualisierung dort vereinheitlicht, wo sie CarPlay erreicht.
@MainActor
enum CarPlayEstimates {
    private static var installed = false
    /// Das „…“-Fenster der laufenden Fahrt – seine Ankunftsangabe läuft mit (sonst Stand vom Start, 01.12.)
    @available(iOS 27, *) static weak var optionsPanel: CPMapPanel? {
        get { panelBox as? CPMapPanel }
        set { panelBox = newValue }
    }
    private static weak var panelBox: AnyObject?

    static func install() {
        guard !installed else { return }
        installed = true
        swap(CPMapTemplate.self, "updateTravelEstimates:forTrip:withTimeRemainingColor:",
             #selector(CPMapTemplate.meeterz_updateTravelEstimates(_:forTrip:withTimeRemainingColor:)))
        swap(CPNavigationSession.self, "updateTravelEstimates:forManeuver:",
             #selector(CPNavigationSession.meeterz_updateTravelEstimates(_:forManeuver:)))
    }

    private static func swap(_ cls: AnyClass, _ original: String, _ replacement: Selector) {
        guard let a = class_getInstanceMethod(cls, NSSelectorFromString(original)),
              let b = class_getInstanceMethod(cls, replacement) else {
            Diag.log("CarPlay-Angaben: \(original) nicht gefunden – Mapbox-Rundung bleibt")
            return
        }
        method_exchangeImplementations(a, b)
    }

    /// Eigene Rundung (wie überall in der App), bei der Ankunft zusätzlich der Akku am Ziel (iOS 27)
    static func normalize(_ e: CPTravelEstimates, battery: Bool) -> CPTravelEstimates {
        let distance = ManeuverGuidance.rounded(e.distanceRemaining.converted(to: .meters))
        if #available(iOS 27, *) {
            var details: [CPRouteDetail] = e.routeDetails ?? []
            if battery, details.isEmpty, ChargeMonitor.shared.arrivalIsDestination,
               let percent = ChargeMonitor.shared.arrivalPercent {
                details = [CPRouteDetail(batteryLevel: max(0, min(100, percent.rounded())))]
            }
            return CPTravelEstimates(distanceRemaining: distance, distanceRemainingToDisplay: distance,
                                     timeRemaining: e.timeRemaining, routeDetails: details)
        }
        return CPTravelEstimates(distanceRemaining: distance, timeRemaining: e.timeRemaining)
    }
}

extension CPMapTemplate {
    // Nach dem Tausch zeigt dieser Name auf CarPlays Original
    @objc func meeterz_updateTravelEstimates(_ estimates: CPTravelEstimates, forTrip trip: CPTrip,
                                             withTimeRemainingColor color: CPTimeRemainingColor) {
        let normalized = MainActor.assumeIsolated { CarPlayEstimates.normalize(estimates, battery: true) }
        meeterz_updateTravelEstimates(normalized, forTrip: trip, withTimeRemainingColor: color)
        if #available(iOS 27, *) {
            MainActor.assumeIsolated { CarPlayEstimates.optionsPanel?.buttonConfiguration?.travelEstimates = normalized }
        }
    }
}

extension CPNavigationSession {
    @objc func meeterz_updateTravelEstimates(_ estimates: CPTravelEstimates, forManeuver maneuver: CPManeuver) {
        meeterz_updateTravelEstimates(MainActor.assumeIsolated { CarPlayEstimates.normalize(estimates, battery: false) },
                                      forManeuver: maneuver)
    }
}
