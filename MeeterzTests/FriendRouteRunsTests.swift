import XCTest
import CoreLocation
@testable import Meeterz

final class FriendRouteRunsTests: XCTestCase {
    private func c(_ lat: Double, _ lng: Double) -> CLLocationCoordinate2D { .init(latitude: lat, longitude: lng) }

    /// Freund fährt 1 km nach Norden, dann 1 km nach Osten; meine Route liegt nur auf dem Ost-Stück → das wird grün.
    /// Sein Standort halb auf dem Nord-Stück: davor ist nichts mehr markiert.
    func testSharedAndTrimmed() {
        let friend = [c(51.400, 6.700), c(51.409, 6.700), c(51.409, 6.7144)]
        let mine = FriendRouteRuns.Grid([c(51.4091, 6.6990), c(51.4091, 6.7150), c(51.420, 6.7150)])
        let runs = FriendRouteRuns.runs(friend: friend, position: c(51.4045, 6.7001), mine: mine)
        XCTAssertEqual(runs.map(\.shared), [false, true])
        XCTAssertEqual(runs[0].coordinates.first!.latitude, 51.4045, accuracy: 1e-4)
        XCTAssertEqual(runs[1].coordinates.last!.longitude, 6.7144, accuracy: 1e-6)
    }

    /// Nur eine Kreuzung gemeinsam: kein grünes Stück
    func testCrossingStaysFriendColor() {
        let friend = [c(51.400, 6.700), c(51.410, 6.700)]
        let mine = FriendRouteRuns.Grid([c(51.405, 6.690), c(51.405, 6.710)])
        XCTAssertEqual(FriendRouteRuns.runs(friend: friend, position: nil, mine: mine).map(\.shared), [false])
    }
}
