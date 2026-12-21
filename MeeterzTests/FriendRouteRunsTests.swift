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
        // Gemeinsames Stück liegt genau auf meiner Linie (11 m nördlich der Freundes-Linie)
        XCTAssertTrue(runs[1].coordinates.allSatisfy { abs($0.latitude - 51.4091) < 1e-7 })
    }

    /// Nur eine Kreuzung gemeinsam: kein grünes Stück
    func testCrossingStaysFriendColor() {
        let friend = [c(51.400, 6.700), c(51.410, 6.700)]
        let mine = FriendRouteRuns.Grid([c(51.405, 6.690), c(51.405, 6.710)])
        XCTAssertEqual(FriendRouteRuns.runs(friend: friend, position: nil, mine: mine).map(\.shared), [false])
    }
}

final class PassedBetweenTests: XCTestCase {
    private func c(_ lat: Double, _ lng: Double) -> CLLocationCoordinate2D { .init(latitude: lat, longitude: lng) }

    /// Gegenverkehr auf derselben Straße: er von Nord nach Süd, ich von Süd nach Nord, 30 s – vorbei
    func testOncomingPassed() {
        XCTAssertTrue(Passengers.passedBetween(friend: (c(51.405, 6.70), c(51.395, 6.7003)),
                                               me: (c(51.395, 6.70), c(51.405, 6.7003)), seconds: 30))
    }

    /// Parallelstraße 400 m daneben: nicht vorbei
    func testParallelRoadNotPassed() {
        XCTAssertFalse(Passengers.passedBetween(friend: (c(51.405, 6.706), c(51.395, 6.706)),
                                                me: (c(51.395, 6.70), c(51.405, 6.70)), seconds: 30))
    }

    /// Noch aufeinander zu (nicht vorbei)
    func testStillApproaching() {
        XCTAssertFalse(Passengers.passedBetween(friend: (c(51.410, 6.70), c(51.405, 6.70)),
                                                me: (c(51.390, 6.70), c(51.395, 6.70)), seconds: 30))
    }
}
