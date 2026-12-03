import UIKit
import SwiftUI
import CoreLocation
import MapboxNavigationUIKit

/// Zeitleiste „Wer ist wann da“ in CarPlay: kleine Einblendung unten links auf der Navigationskarte, nur solange noch
/// jemand zum selben Ziel fährt (oder schon dort ist). Damit sie nie Pfeil und Route überdeckt, wird der sichere Bereich
/// der Navigationsansicht unten um ihre Höhe vergrößert: Mapbox rechnet die Kamera daraus und setzt den Fahrzeugpfeil
/// darüber (ein direkt gesetzter Kamera-Abstand wurde von Mapbox wieder überschrieben). Zu wenig Platz: keine Einblendung.
@MainActor
final class CarPlayTimeline {
    static let shared = CarPlayTimeline()
    private var host: UIHostingController<AnyView>?
    private var timer: Timer?
    private weak var insetController: UIViewController?

    func start() {
        stop()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
            Task { @MainActor in CarPlayTimeline.shared.update() }
        }
        update()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        hide()
    }

    func update() {
        let app = AppModel.shared
        let nav = app.navigation
        guard CarPlayController.shared.isConnected, nav.isNavigating, let dest = nav.destination,
              let vc = CarPlayController.shared.manager.carPlayNavigationViewController, let view = vc.view else { return hide() }
        var items: [ArrivalTimeline.Item] = []
        for item in app.friendsOnMap where !Passengers.shared.riding.contains(item.friend.friendId) {
            let id = item.friend.friendId
            guard !app.routes.withdrew(id, from: dest.coordinate) else { continue }
            let here = item.position.coordinate.distance(to: dest.coordinate) < 150
            let route = app.routes.route(of: id, to: dest.coordinate)
            guard here || route != nil else { continue }
            items.append(.init(id: id.uuidString, name: item.friend.firstName, color: FriendPalette.routeColor(for: id), eta: route?.eta, here: here))
        }
        guard !items.isEmpty else { return hide() }
        items.append(.init(id: "me", name: String(localized: "Du"), color: Color(uiColor: Theme.mintUI), eta: nav.liveEta, here: false))

        // Sicherer Bereich des CarPlay-Fensters – ohne unseren Zuschlag und ohne Mapbox' eigene Ränder, sonst schwebt die
        // Einblendung zu hoch über dem unteren Rand (16.11.)
        let base = view.window?.safeAreaInsets ?? {
            var b = view.safeAreaInsets; b.bottom -= vc.additionalSafeAreaInsets.bottom; return b
        }()
        let safe = view.bounds.inset(by: base)
        let width = min(340, safe.width * 0.5)
        let timeline = ArrivalTimeline(items: items, layoutWidth: width - 24)
        // Höhe genau nach Inhalt (Name, Zeitleiste, Rand) – vorher fest 104 pt, darunter blieb ein leerer Streifen (20.11.)
        let size = CGSize(width: width, height: 8 + 16 + timeline.height(width: width - 24) + 8)
        // Kleine Anzeige: lieber keine Zeitleiste, als die Route zu verdrängen
        guard size.height < safe.height * 0.35 else { return hide() }
        let content = AnyView(
            VStack(alignment: .leading, spacing: 0) {
                Text(dest.name).font(.system(size: 12, weight: .medium, design: .rounded)).frame(height: 16)
                    .foregroundStyle(Color(white: 1, opacity: 0.7)).lineLimit(1)
                timeline
            }
            .padding(.horizontal, 12).padding(.top, 8)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            // Deckend: durchscheinende Kartenbeschriftungen machten die Namen unruhig (20.11.)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color(red: 0.067, green: 0.09, blue: 0.098)))
            .environment(\.colorScheme, .dark)
        )
        let h = host ?? UIHostingController(rootView: content)
        h.rootView = content
        if h.view.superview !== view {
            h.view.removeFromSuperview()
            h.view.backgroundColor = .clear
            h.view.isUserInteractionEnabled = false
            // Der Host liegt genau im unteren Rand, den wir selbst (für den Fahrzeugpfeil) als unsicher markieren – ohne das
            // schob SwiftUI den Inhalt um diesen Rand nach oben, die Einblendung schwebte mitten im Bild (24.11./02.12.)
            h.safeAreaRegions = []
            view.addSubview(h.view)
        }
        // Ganz unten an den Rand: CarPlays sicherer Bereich endet unten über der Ankunftskarte (links daneben) – die
        // Einblendung stand mitten im Bild (24.11.). Waagerecht liegt sie rechts der Karte, unten ist also frei.
        h.view.frame = CGRect(x: safe.minX + 10, y: view.bounds.maxY - size.height - 8,
                              width: size.width, height: size.height)
        host = h
        // Fahrzeugpfeil über die Einblendung schieben
        let extra = size.height + 12
        if vc.additionalSafeAreaInsets.bottom != extra {
            vc.additionalSafeAreaInsets.bottom = extra
            Diag.log("CarPlay-Zeitleiste: Kamera um \(Int(extra)) pt angehoben")
        }
        insetController = vc
    }

    private func hide() {
        host?.view.removeFromSuperview()
        host = nil
        insetController?.additionalSafeAreaInsets = .zero
        insetController = nil
    }
}
