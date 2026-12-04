import XCTest
@testable import HerdrKit

/// The board reads the tasks a script ranks, and carries the owner's order and notes back.
final class BoardTests: XCTestCase {
    private let published = """
    {"generated_at":"2026-12-04T02:15:50Z","items":[
     {"id":"r2:moss","rank":1,"title":"MOSS in production","state":"blocked","blocked_on":"the 13:00Z roll",
      "blocked_since":"2026-12-03T23:25:00Z","next":"13:00Z roll","eta":"about 14:00Z","updated_at":"2026-12-04T02:09:18Z","ended_at":null},
     {"id":"r2:email","rank":2,"title":"Lifecycle email live","state":"blocked","blocked_on":"the production slot",
      "blocked_since":"2026-12-03T01:13:00Z","next":null,"eta":null,"ended_at":null},
     {"id":"r2:sync","rank":3,"title":"Feed sync","state":"done","blocked_on":null,"blocked_since":null,"ended_at":"2026-12-03T10:15:00Z"},
     {"id":"r2:release","rank":4,"title":"Whole-master release","state":"moving","blocked_on":"","blocked_since":null},
     {"id":"r2:later","rank":5,"state":"parked"}]}
    """

    /// What `boardReadCommand` prints: the board, the order file, then each note file.
    private func files(order: String? = nil, notes: [String] = []) -> Data {
        let line = "\n" + BoardFiles.separator + "\n"
        return Data((published + line + (order ?? "") + notes.map { line + $0 }.joined()).utf8)
    }

    func testTheBoardIsItsOpenTasksByRankThenTheFinishedOnes() throws {
        let (board, order) = try BoardFiles.parse(files())
        XCTAssertEqual(order, BoardOrder(), "no order file is an empty order")
        XCTAssertEqual(board.generatedAt, Date(timeIntervalSince1970: 1_796_350_550))
        XCTAssertEqual(board.open(order: order).map(\.id), ["r2:moss", "r2:email", "r2:release", "r2:later"])
        XCTAssertEqual(board.done.map(\.id), ["r2:sync"])
        XCTAssertFalse(board.waits(for: order))

        let moss = board.items[0]
        XCTAssertEqual(moss.blockedOn, "the 13:00Z roll")
        XCTAssertEqual(moss.blockedFor(at: board.generatedAt), 2 * 3600 + 50 * 60 + 50)
        XCTAssertEqual(board.blockedLongest, "r2:email", "the one to look at first")
        // What a task leaves out, or a state from a later script, does not cost the board.
        XCTAssertNil(board.items[3].blockedOn, "an empty reason is none")
        XCTAssertNil(board.items[3].blockedFor(at: board.generatedAt))
        XCTAssertEqual(board.items[4].title, "r2:later")
        XCTAssertEqual(board.items[4].state, .moving)
    }

    func testAHalfWrittenBoardIsNotOne() {
        XCTAssertThrowsError(try BoardFiles.parse(Data(published.prefix(200).utf8)))
        XCTAssertThrowsError(try BoardFiles.parse(Data()))
    }

    func testTheOwnersOrderShowsUntilTheScriptPublishesItsOwn() throws {
        // Moved after the board was generated: his order shows, and waits for the script.
        let newer = #"{"order":["r2:release","r2:moss"],"order_at":"2026-12-04T02:20:00Z"}"#
        let note = #"{"at":"2026-12-04T02:21:00Z","id":"r2:email","text":"test email first"}"#
        let (board, order) = try BoardFiles.parse(files(order: newer, notes: [note]))
        XCTAssertEqual(board.open(order: order).map(\.id), ["r2:release", "r2:moss", "r2:email", "r2:later"],
                       "tasks the order does not name keep their rank order after it")
        XCTAssertTrue(board.waits(for: order))
        XCTAssertEqual(order.notes["r2:email"]?.text, "test email first")

        // The script has published since: its ranks rule, the note stays.
        let older = newer.replacingOccurrences(of: "2026-12-04T02:20:00Z", with: "2026-12-04T02:10:00Z")
        let settled = try BoardFiles.parse(files(order: older, notes: [note])).order
        XCTAssertEqual(board.open(order: settled).map(\.id), ["r2:moss", "r2:email", "r2:release", "r2:later"])
        XCTAssertFalse(board.waits(for: settled))
        XCTAssertEqual(settled.notes.count, 1)

        // A newer order that is the board's own order waits for nothing.
        let same = BoardOrder(order: ["r2:moss", "r2:email", "r2:release", "r2:later"], orderAt: .distantFuture)
        XCTAssertFalse(board.waits(for: same))
        // An order file that is not one is no order; the notes beside it still read.
        XCTAssertEqual(try BoardFiles.parse(files(order: "{\"order\":")).order, BoardOrder())
        XCTAssertEqual(try BoardFiles.parse(files(order: "{\"order\":", notes: [note])).order.notes.count, 1)
    }

    func testTheOrderAndEachNoteAreFilesOfTheirOwn() throws {
        let order = BoardOrder(order: ["r2:a/b", "r2:c"], orderAt: Date(timeIntervalSince1970: 1_796_350_800))
        let note = BoardOrder.Note(text: "it's \"urgent\" \\ !", at: Date(timeIntervalSince1970: 1_796_350_860))
        // The order file holds the order alone: a note written meanwhile is not its to lose.
        let orderJSON = String(decoding: BoardFiles.encode(BoardOrder(order: order.order, orderAt: order.orderAt, notes: ["r2:c": note])), as: UTF8.self)
        XCTAssertEqual(orderJSON, #"{"order":["r2:a/b","r2:c"],"order_at":"2026-12-04T02:20:00Z"}"#)
        let noteJSON = String(decoding: BoardFiles.encode(note: note, for: "r2:c"), as: UTF8.self)
        XCTAssertEqual(noteJSON, #"{"at":"2026-12-04T02:21:00Z","id":"r2:c","text":"it's \"urgent\" \\ !"}"#)
        XCTAssertEqual(try BoardFiles.parse(files(order: orderJSON, notes: [noteJSON])).order,
                       BoardOrder(order: order.order, orderAt: order.orderAt, notes: ["r2:c": note]))
        // No move yet: no time of one.
        XCTAssertEqual(String(decoding: BoardFiles.encode(BoardOrder()), as: UTF8.self), #"{"order":[]}"#)

        // Two files for one task: the later note. One that does not read, or says nothing, is none.
        let earlier = #"{"at":"2026-12-04T02:00:00Z","id":"r2:c","text":"earlier"}"#
        // A file that ends in a newline, as one written by hand does.
        let other = #"{"at":"2026-12-04T02:05:00Z","id":"r2:moss","text":"another task's"}"# + "\n"
        let read = try BoardFiles.parse(files(notes: [noteJSON, earlier, #"{"id":"r2:x","#, other, #"{"at":"2026-12-04T02:06:00Z","id":"r2:y","text":""}"#])).order
        XCTAssertEqual(read.notes.mapValues(\.text), ["r2:c": note.text, "r2:moss": "another task's"])

        // A note's file is named by a hash of the task's id: any id is a safe name.
        let name = BoardFiles.noteName(for: "r2:a/b '$(id)' ../x")
        XCTAssertEqual(name.count, 64)
        XCTAssertTrue(name.allSatisfy { $0.isHexDigit && !$0.isUppercase }, name)
        XCTAssertEqual(name, BoardFiles.noteName(for: "r2:a/b '$(id)' ../x"))
        XCTAssertNotEqual(name, BoardFiles.noteName(for: "r2:c"))
        XCTAssertEqual(BoardFiles.noteName(for: "abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testAStretchOfTimeReadsInItsTwoLargestUnits() {
        XCTAssertEqual(BoardTime.span(-5), "0 min")
        XCTAssertEqual(BoardTime.span(59 * 60 + 59), "59 min")
        XCTAssertEqual(BoardTime.span(3 * 3600 + 12 * 60), "3 h 12 min")
        XCTAssertEqual(BoardTime.span(25 * 3600 + 2 * 60), "25 h 2 min")
        XCTAssertEqual(BoardTime.span(53 * 3600 + 40 * 60), "2 d 5 h")
    }
}
