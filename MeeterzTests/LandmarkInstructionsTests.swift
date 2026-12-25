import XCTest
@testable import Meeterz

final class LandmarkInstructionsTests: XCTestCase {
    func testPhrases() {
        XCTAssertEqual(LandmarkInstructions.phrase(landmark: .trafficLight, ordinal: 1, direction: "rechts", road: nil),
                       "An der nächsten Ampel rechts abbiegen")
        XCTAssertEqual(LandmarkInstructions.phrase(landmark: .trafficLight, ordinal: 2, direction: "links", road: "Hauptstraße"),
                       "An der zweiten Ampel links abbiegen auf Hauptstraße")
        XCTAssertEqual(LandmarkInstructions.phrase(landmark: .stopSign, ordinal: 2, direction: "links", road: nil),
                       "Am zweiten Stoppschild links abbiegen")
        XCTAssertNil(LandmarkInstructions.phrase(landmark: .trafficLight, ordinal: 4, direction: "rechts", road: nil))
    }

    func testSpokenDistanceFollowsScreen() {
        XCTAssertEqual(SpokenDistance.actual(in: "In 2 Kilometern An der Ausfahrt 6 abfahren.", distance: 1_720),
                       "In 1,7 Kilometern An der Ausfahrt 6 abfahren.")
        XCTAssertEqual(SpokenDistance.actual(in: "In 400 Metern rechts abbiegen.", distance: 412), "In 400 Metern rechts abbiegen.")
        XCTAssertEqual(SpokenDistance.actual(in: "In 2 Kilometern rechts halten.", distance: 1_010), "In einem Kilometer rechts halten.")
        XCTAssertEqual(SpokenDistance.actual(in: "7 Kilometer weiter auf der A 42 fahren.", distance: 6_600),
                       "Ungefähr 7 Kilometer weiter auf der A 42 fahren.")   // ab 2 km „ungefähr“ (26.12.)
        XCTAssertEqual(SpokenDistance.actual(in: "25 Kilometer weiter auf der A 59 fahren.", distance: 24_300),
                       "24 Kilometer weiter auf der A 59 fahren.")
        XCTAssertEqual(SpokenDistance.actual(in: "Jetzt rechts abbiegen.", distance: 60), "Jetzt rechts abbiegen.")
    }
}
