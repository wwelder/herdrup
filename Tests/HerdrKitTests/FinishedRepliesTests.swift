import XCTest
@testable import HerdrKit

final class FinishedRepliesTests: XCTestCase {
    private func user(_ id: String, at ms: UInt64) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: ms, kind: .user(text: "go", author: .owner))
    }
    private func reply(_ id: String, _ text: String, final: Bool = true, at ms: UInt64) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: ms, kind: .reply(text: text, final: final))
    }
    private func end(_ id: String, _ status: TranscriptTurnEndStatus = .done, at ms: UInt64) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: ms, kind: .turnEnd(status: status, error: nil))
    }

    func testTheTurnsThatEndedSinceListeningBeganEachOnce() {
        let page = [
            user("u0", at: 10), reply("a0", "Before.", at: 20), end("e0", at: 30),          // ended before
            user("u1", at: 100), reply("m1", "Looking…", final: false, at: 110),
            reply("a1", "One.", at: 120), end("e1", at: 130),
            user("u2", at: 140), reply("a2", "Stopped.", at: 150), end("e2", .aborted, at: 160),
            user("u3", at: 170), reply("m3", "Only an update", final: false, at: 180), end("e3", at: 190),
            user("u4", at: 200), reply("a4", "Four.", at: 210), end("e4", at: 220),
            user("u5", at: 230), reply("a5", "Still writing", at: 240),                      // not ended
        ]
        let turns = FinishedReplies.turns(in: page, since: 50, excluding: [])
        XCTAssertEqual(turns.map(\.answer), ["One.", "Four."])
        XCTAssertEqual(FinishedReplies.turns(in: page, since: 50, excluding: ["e1"]).map(\.answer), ["Four."])
    }
}
