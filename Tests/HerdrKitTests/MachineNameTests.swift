import XCTest
@testable import HerdrKit

final class MachineNameTests: XCTestCase {
    func testAnExactNameFindsTheMachine() {
        XCTAssertEqual(MachineName.pick("penthouse", among: [("r2", "r2"), ("Penthouse", "10.0.0.5")]), 1)
        XCTAssertEqual(MachineName.pick("penthouse", among: [("r2", "r2"), ("3090", "penthouse:2222")]), 1)
        XCTAssertEqual(MachineName.pick("Penthouse ", among: [("box", "PENTHOUSE")]), 0)
        // A Tailscale name saved in full is found by that full name.
        XCTAssertEqual(MachineName.pick("penthouse.tail1234.ts.net", among: [("3090", "penthouse.tail1234.ts.net")]), 0)
    }

    func testNoNearMatches() {
        // The intended machine is saved by address; a short name of another domain's host
        // must not stand in for it (review of #42).
        XCTAssertNil(MachineName.pick("penthouse", among: [("3090", "100.107.196.116"), ("x", "penthouse.other.ts.net")]))
        XCTAssertNil(MachineName.pick("penthouse", among: [("3090", "penthouse.tail1234.ts.net")]))
        XCTAssertNil(MachineName.pick("100", among: [("x", "100.107.196.116")]))
    }

    func testNoneOrSeveralIsNil() {
        XCTAssertNil(MachineName.pick("penthouse", among: [("r2", "r2")]))
        XCTAssertNil(MachineName.pick("penthouse", among: [("penthouse", "a"), ("b", "penthouse")]))
    }
}
