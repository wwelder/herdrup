import XCTest
@testable import HerdrKit

/// A reprint is followed through the bytes from its scrollback wipe to its real end, so the
/// terminal's cover never comes off in the middle and shows the transcript running past.
final class TerminalReprintTrackingTests: XCTestCase {
    private let wipe = "\u{1b}[2J\u{1b}[3J\u{1b}[H"
    private let begin = "\u{1b}[?2026h", end = "\u{1b}[?2026l"

    private func opened() -> TerminalReprint {
        var reprint = TerminalReprint()
        reprint.opened(at: 100)
        return reprint
    }

    func testABatchedReprintRunsUntilItsBatchEndsHoweverSlowlyItArrives() {
        var reprint = opened()
        XCTAssertNil(reprint.read(Data("prompt".utf8), at: 100.1))
        XCTAssertEqual(reprint.read(Data((wipe + begin + "row 0\r\n").utf8), at: 100.5), .began)
        // Past SwiftTerm's own 1 s limit on a batch, with a stall longer than the quiet time.
        XCTAssertNil(reprint.read(Data("row 1\r\n".utf8), at: 101.2))
        XCTAssertTrue(reprint.isRunning(at: 102.4))
        XCTAssertEqual(reprint.read(Data(("row 2" + end).utf8), at: 102.5), .ended)
        XCTAssertFalse(reprint.isRunning(at: 102.5))
    }

    func testAWipeInsideABatchBegunEarlierEndsWithThatBatch() {
        var reprint = opened()
        XCTAssertNil(reprint.read(Data(begin.utf8), at: 100.1))
        XCTAssertEqual(reprint.read(Data((wipe + "row").utf8), at: 100.2), .began)
        XCTAssertTrue(reprint.isRunning(at: 101.5))
        XCTAssertEqual(reprint.read(Data(end.utf8), at: 101.6), .ended)
    }

    func testAReprintWithoutABatchEndsWhenItsOutputStops() {
        var reprint = opened()
        XCTAssertEqual(reprint.read(Data((wipe + "row 0").utf8), at: 100.5), .began)
        XCTAssertNil(reprint.read(Data("row 1".utf8), at: 100.7))
        XCTAssertTrue(reprint.isRunning(at: 100.9))
        XCTAssertFalse(reprint.isRunning(at: 100.96))
    }

    func testAReprintInOneChunkBeginsAndIsOver() {
        var reprint = opened()
        XCTAssertEqual(reprint.read(Data((begin + wipe + "all" + end).utf8), at: 100.5), .began)
        XCTAssertFalse(reprint.isRunning(at: 100.5))
    }

    func testSequencesSplitAcrossChunksAreSeenOnce() {
        var reprint = opened()
        XCTAssertNil(reprint.read(Data("\u{1b}[2J\u{1b}[3".utf8), at: 100.1))
        XCTAssertEqual(reprint.read(Data("J\u{1b}[H\u{1b}[?20".utf8), at: 100.2), .began)
        XCTAssertNil(reprint.read(Data("26hrow".utf8), at: 100.3))
        XCTAssertTrue(reprint.isRunning(at: 101))
        XCTAssertNil(reprint.read(Data("\u{1b}[?2026".utf8), at: 101))
        XCTAssertEqual(reprint.read(Data("l".utf8), at: 101.1), .ended)
        XCTAssertNil(reprint.read(Data("x".utf8), at: 101.2), "the end is not read twice")
    }

    func testOnlyAWipeSoonAfterThePaneOpenedCounts() {
        var never = TerminalReprint()
        XCTAssertNil(never.read(Data(wipe.utf8), at: 5))
        var late = opened()
        XCTAssertNil(late.read(Data(wipe.utf8), at: 100 + TerminalReprint.window))
        // Slower than the 2 s the terminal once allowed: still the answer to the resize.
        var slow = opened()
        XCTAssertEqual(slow.read(Data(wipe.utf8), at: 104), .began)
    }

    func testAKeyframeAndTheCeilingEndIt() {
        var reprint = opened()
        _ = reprint.read(Data((wipe + begin).utf8), at: 100.5)
        XCTAssertFalse(reprint.isRunning(at: 100.5 + TerminalReprint.ceiling))
        reprint.reset()
        XCTAssertFalse(reprint.isRunning(at: 100.6))
        XCTAssertNil(reprint.read(Data(end.utf8), at: 100.7))
    }

    func testABatchSetTogetherWithOtherModesCounts() {
        var reprint = opened()
        XCTAssertEqual(reprint.read(Data((wipe + "\u{1b}[?25;20").utf8), at: 100.5), .began)
        XCTAssertNil(reprint.read(Data("26hrow".utf8), at: 100.6))
        XCTAssertTrue(reprint.isRunning(at: 102))
        XCTAssertNil(reprint.read(Data("\u{1b}[?25l\u{1b}[?12026l".utf8), at: 102), "other modes end nothing")
        XCTAssertEqual(reprint.read(Data("\u{1b}[?2026;25l".utf8), at: 102.1), .ended)
    }

    func testABatchWhoseEndNeverCameDoesNotHoldALaterReprint() {
        var reprint = opened()
        XCTAssertNil(reprint.read(Data(begin.utf8), at: 100))
        XCTAssertEqual(reprint.read(Data(wipe.utf8), at: 107), .began)
        XCTAssertFalse(reprint.isRunning(at: 107.3))
    }

    func testModesAreReadAsNumbersLikeSwiftTermReadsThem() {
        var reprint = opened()
        XCTAssertEqual(reprint.read(Data((wipe + "\u{1b}[?02026h").utf8), at: 100.5), .began)
        XCTAssertTrue(reprint.isRunning(at: 102))
        let many = (1...60).map(String.init).joined(separator: ";")
        XCTAssertEqual(reprint.read(Data("\u{1b}[?\(many):02026l".utf8), at: 102), .ended)
        XCTAssertNil(reprint.read(Data("\u{1b}[2026h\u{1b}[13J".utf8), at: 102.1), "neither is the sequence meant")
        XCTAssertEqual(reprint.read(Data("\u{1b}[03J".utf8), at: 102.2), .began)
    }

    func testItsTimesAreCountedFromItsWipeAndItsLastOutput() throws {
        var reprint = opened()
        _ = reprint.read(Data(wipe.utf8), at: 101)
        XCTAssertEqual(try XCTUnwrap(reprint.runsFor(at: 101.1)), 0.15, accuracy: 0.001)
        XCTAssertNil(reprint.runsFor(at: 101.3))
        _ = reprint.read(Data((wipe + begin).utf8), at: 102)
        reprint.opened(at: 103)
        XCTAssertEqual(try XCTUnwrap(reprint.runsFor(at: 103)), 5, accuracy: 0.001, "showing it again adds nothing")
    }
}
