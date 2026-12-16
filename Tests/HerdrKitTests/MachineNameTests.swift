import XCTest
@testable import HerdrKit

final class MachineNameTests: XCTestCase {
    func testANameFindsTheMachineHoweverItWasSaved() {
        XCTAssertEqual(MachineName.pick("penthouse", among: [("r2", "r2"), ("Penthouse", "10.0.0.5")]), 1)
        XCTAssertEqual(MachineName.pick("penthouse", among: [("r2", "r2"), ("3090", "penthouse:2222")]), 1)
        XCTAssertEqual(MachineName.pick("Penthouse ", among: [("box", "PENTHOUSE")]), 0)
        // A Tailscale name saved in full.
        XCTAssertEqual(MachineName.pick("penthouse", among: [("3090", "penthouse.tail1234.ts.net")]), 0)
    }

    func testAnExactNameWinsOverAFirstPart() {
        XCTAssertEqual(MachineName.pick("prod", among: [("prod", "10.0.0.5"), ("x", "prod.other.ts.net")]), 0)
    }

    func testNoneOrSeveralIsNil() {
        XCTAssertNil(MachineName.pick("penthouse", among: [("r2", "r2")]))
        XCTAssertNil(MachineName.pick("penthouse", among: [("penthouse", "a"), ("b", "penthouse")]))
        XCTAssertNil(MachineName.pick("penthouse", among: [("a", "penthouse.x.ts.net"), ("b", "penthouse.y.ts.net")]))
        // An address's first part is not a name.
        XCTAssertNil(MachineName.pick("100", among: [("x", "100.107.196.116")]))
    }
}
