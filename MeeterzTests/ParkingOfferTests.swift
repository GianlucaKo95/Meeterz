import XCTest
import CoreLocation
@testable import Meeterz

/// Wie Android ParkingOfferTest
@MainActor
final class ParkingOfferTests: XCTestCase {
    func testPublicLotsSortedAndDeduplicated() {
        let dest = CLLocationCoordinate2D(latitude: 51.4300, longitude: 6.7600)
        let elements: [[String: Any]] = [
            ["lat": 51.4330, "lon": 6.7600, "tags": ["amenity": "parking", "parking": "multi-storey", "name": "P2 City", "fee": "yes"]],
            // dasselbe Parkhaus noch einmal als Fläche
            ["center": ["lat": 51.4331, "lon": 6.7601], "tags": ["amenity": "parking", "name": "P2 City"]],
            ["lat": 51.4310, "lon": 6.7600, "tags": ["amenity": "parking", "parking": "underground"]],
            ["lat": 51.4305, "lon": 6.7600, "tags": ["amenity": "parking", "name": "Mitarbeiter", "access": "private"]],
        ]
        let lots = ParkingOffer.parse(elements, destination: dest)
        // Ohne Namen heißt die Tiefgarage nach ihrer Art (übersetzt – der Simulator läuft auf Englisch)
        XCTAssertEqual(lots.count, 2)
        XCTAssertEqual(lots[0].name, lots[0].kind)
        XCTAssertEqual(lots[1].name, "P2 City")
        XCTAssertEqual(lots[1].fee, true)
        XCTAssertNil(lots[0].fee)
    }

    /// Parkangebot nur in der Innenstadt oder an einem Ort von Interesse – nicht in der Wohnstraße (29.12.)
    func testBusyOnlyDowntownOrPointOfInterest() {
        let dest = CLLocationCoordinate2D(latitude: 51.4300, longitude: 6.7600)
        let lot: [String: Any] = ["lat": 51.4330, "lon": 6.7600, "tags": ["amenity": "parking", "name": "P2"]]
        XCTAssertNil(ParkingOffer.busy([lot], destination: dest))
        // Stadtmitte rund 1 km entfernt
        let city: [String: Any] = ["lat": 51.4390, "lon": 6.7600, "tags": ["place": "city", "name": "Duisburg"]]
        XCTAssertEqual(ParkingOffer.busy([lot, city], destination: dest), "Innenstadt Duisburg")
        // Kleinstadt-Mitte 1 km entfernt: zu weit
        let town: [String: Any] = ["lat": 51.4390, "lon": 6.7600, "tags": ["place": "town", "name": "Moers"]]
        XCTAssertNil(ParkingOffer.busy([town], destination: dest))
        // Café direkt am Ziel
        let cafe: [String: Any] = ["lat": 51.4302, "lon": 6.7600, "tags": ["amenity": "cafe", "name": "Café Ella"]]
        XCTAssertEqual(ParkingOffer.busy([cafe], destination: dest), "Ort von Interesse: Café Ella")
    }
}
