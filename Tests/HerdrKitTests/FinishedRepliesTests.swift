import XCTest
@testable import HerdrKit

final class FinishedRepliesTests: XCTestCase {
    private func reply(_ id: String, _ text: String, final: Bool = true) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: 0, kind: .reply(text: text, final: final))
    }
    private func end(_ id: String) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: 0, kind: .turnEnd(status: .done, error: nil))
    }

    func testEachFinalAnswerIsReadOnceWhenItsTurnEnds() {
        var replies = FinishedReplies(baseline: [reply("old", "Old answer."), end("e0")])
        // What was there before listening, repeated, is not new.
        XCTAssertEqual(replies.take([reply("old", "Old answer."), end("e0")]), [])
        // A mid-task update is never read; the final answer waits for its turn's end.
        XCTAssertEqual(replies.take([reply("u1", "Looking…", final: false), reply("a1", "Half")]), [])
        XCTAssertEqual(replies.take([reply("a1", "Half done."), end("e1")]), ["Half done."])
        XCTAssertEqual(replies.take([reply("a1", "Half done."), end("e1")]), [], "read twice")
        // Two turns between two reads: both, in order.
        XCTAssertEqual(replies.take([reply("a2", "Two."), end("e2"), reply("a3", "Three."), end("e3")]),
                       ["Two.", "Three."])
        // An old turn's end coming back does not cut a turn still running short.
        XCTAssertEqual(replies.take([reply("a4", "Four"), end("e3")]), [])
    }
}
