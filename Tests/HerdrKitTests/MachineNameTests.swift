import XCTest
@testable import HerdrKit

final class MachineNameTests: XCTestCase {
    func testANameFindsTheMachineHoweverItWasSaved() {
        XCTAssertEqual(MachineName.pick("penthouse", among: [("r2", "r2"), ("Penthouse", "10.0.0.5")]), 1)
        XCTAssertEqual(MachineName.pick("penthouse", among: [("r2", "r2"), ("3090", "penthouse:2222")]), 1)
        XCTAssertEqual(MachineName.pick("penthouse", among: [("3090", "penthouse.tail1234.ts.net")]), 0)
        XCTAssertEqual(MachineName.pick("Penthouse ", among: [("box", "PENTHOUSE")]), 0)
        // Saved by its address: found by what the name resolves to here.
        XCTAssertEqual(MachineName.pick("penthouse", among: [("r2", "100.94.170.15"), ("3090", "100.107.196.116")],
                                        addresses: ["100.107.196.116"]), 1)
        XCTAssertEqual(MachineName.pick("penthouse", among: [("3090", "[fd7a::1]:22")], addresses: ["fd7a::1"]), 0)
    }

    func testNoneOrSeveralIsNil() {
        XCTAssertNil(MachineName.pick("penthouse", among: [("r2", "r2")]))
        XCTAssertNil(MachineName.pick("penthouse", among: [("penthouse", "a"), ("b", "penthouse")]))
        // An address's first part is not a name.
        XCTAssertNil(MachineName.pick("100", among: [("x", "100.107.196.116")]))
        XCTAssertNil(MachineName.pick("penthouse", among: [("a", "100.1.1.1"), ("b", "100.1.1.1")], addresses: ["100.1.1.1"]))
    }
}
