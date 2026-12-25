import XCTest
@testable import Meeterz

/// Wie Android RerouteStartTest
final class RerouteStartTests: XCTestCase {
    func testDropsDepartSentenceAfterReroute() {
        XCTAssertEqual(RerouteStart.trim("Auf Heinrich-Kerlen-Straße Richtung Nordwesten fahren. Dann, in 300 Metern, Leicht nach links auf Am Nellenberg abbiegen."),
                       "In 300 Metern leicht nach links auf Am Nellenberg abbiegen.")
        XCTAssertEqual(RerouteStart.trim("Auf Gartenstraße Richtung Nordosten fahren."), "")
        XCTAssertEqual(RerouteStart.trim("Auf Gartenstraße Richtung Westen fahren. Dann Rechts auf Taubenstraße abbiegen."),
                       "Rechts auf Taubenstraße abbiegen.")
        XCTAssertNil(RerouteStart.trim("Am Ende der Straße links abbiegen auf Südstraße"))
    }

    func testRoughKilometres() {
        XCTAssertEqual(SpokenDistance.actual(in: "In 3,5 Kilometern rechts abbiegen.", distance: 3_480), "In ungefähr 4 Kilometern rechts abbiegen.")
        XCTAssertEqual(SpokenDistance.actual(in: "7 Kilometer weiter der Route folgen.", distance: 7_300), "Ungefähr 7 Kilometer weiter der Route folgen.")
        XCTAssertEqual(SpokenDistance.actual(in: "In 1,5 Kilometern rechts abbiegen.", distance: 1_500), "In 1,5 Kilometern rechts abbiegen.")
        XCTAssertEqual(SpokenDistance.actual(in: "In 4 Kilometern rechts abbiegen.", distance: 4_000), "In 4 Kilometern rechts abbiegen.")
    }
}
