import XCTest
@testable import Meeterz

/// Wie Android TollInfoTest
final class TollInfoTests: XCTestCase {
    private func p(_ c: String?, _ km: Double, motorway: Bool = false, toll: Bool = false) -> TollInfo.Piece {
        TollInfo.Piece(country: c, meters: km * 1000, motorway: motorway, toll: toll)
    }

    func testVignetteOnlyOnMotorway() {
        // Österreich nur auf der Landstraße: keine Vignette; Schweiz auf der Autobahn: Vignette
        let s = TollInfo.summarize([p("DE", 300, motorway: true), p("AT", 20), p("CH", 80, motorway: true)])
        XCTAssertEqual(s, TollInfo.Summary(vignettes: ["CH"], tollMeters: 0))
    }

    func testTollOutsideVignetteCountries() {
        let s = TollInfo.summarize([p("AT", 50, motorway: true, toll: true), p("FR", 120, motorway: true, toll: true), p("FR", 30)])
        XCTAssertEqual(s, TollInfo.Summary(vignettes: ["AT"], tollMeters: 120_000))
    }

    func testNothingInGermany() {
        XCTAssertNil(TollInfo.summarize([p("DE", 500, motorway: true)]))
    }
}
