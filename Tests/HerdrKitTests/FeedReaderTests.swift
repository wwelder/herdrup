import XCTest
@testable import HerdrKit

/// The whole feed put together from what changed (`feed.list_since`).
final class FeedReaderTests: XCTestCase {
    /// Answers each request with the next of `answers` and keeps what was asked.
    private final class Scripted: HerdrTransport, @unchecked Sendable {
        var answers: [String] = []
        var asked: [String] = []
        func roundTrip(_ json: String) async throws -> String {
            let request = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
            let params = request["params"] as? [String: Any]
            asked.append([request["method"] as? String, params?["revision"] as? String].compactMap { $0 }.joined(separator: " "))
            return answers.removeFirst().replacingOccurrences(of: "ID", with: request["id"] as! String)
        }
        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> { .init { $0.finish() } }
    }

    private func card(_ id: String, _ title: String) -> String {
        #"{"source":"fleet","id":"\#(id)","card":"{\"title\":\"\#(title)\"}","read":false}"#
    }
    private func answer(_ revision: String, since: String? = nil, _ cards: [String], gone: [String] = []) -> String {
        let gone = gone.map { #"{"source":"fleet","id":"\#($0)"}"# }.joined(separator: ",")
        return #"{"id":"ID","result":{"type":"feed_list_since","revision":"\#(revision)","# + (since.map { #""since":"\#($0)","# } ?? "")
            + #""cards":[\#(cards.joined(separator: ","))],"gone":[\#(gone)],"messages":[],"orders":[],"requests":[]}}"#
    }
    private let unknown = #"{"id":"ID","error":{"code":"invalid_request","message":"invalid request: unknown variant `feed.list_since`, expected one of `ping`"}}"#

    private func cards(_ listing: HerdrClient.FeedListing?) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (listing?.cards ?? []).map { ($0.id, $0.card ?? "") })
    }

    func testChangesMakeTheWholeListing() async throws {
        let transport = Scripted(), client = HerdrClient(transport: transport), reader = FeedReader()
        transport.answers = [
            answer("r1", [card("a", "A"), card("b", "B"), card("c", "C")]),
            answer("r1", since: "r1", []),
            answer("r2", since: "r1", [card("d", "D"), card("b", "B2")], gone: ["c"]),
            answer("r9", [card("z", "Z")]),
        ]
        let first = try await reader.read(client), same = try await reader.read(client)
        XCTAssertEqual(first?.cards, same?.cards)
        XCTAssertEqual(first?.cards?.count, 3)
        let changed = try await reader.read(client)
        XCTAssertEqual(cards(changed), ["a": #"{"title":"A"}"#, "b": #"{"title":"B2"}"#, "d": #"{"title":"D"}"#])
        XCTAssertEqual(changed?.cards?.map(\.id), ["d", "a", "b"], "a changed card keeps its place")
        XCTAssertNotNil(changed?.requests, "the rest is whole in every answer")
        // A machine that no longer knows the revision sends all there is.
        let restarted = try await reader.read(client)
        XCTAssertEqual(cards(restarted), ["z": #"{"title":"Z"}"#])
        XCTAssertEqual(transport.asked, ["feed.list_since", "feed.list_since r1", "feed.list_since r1", "feed.list_since r2"])
    }

    func testChangesToAnotherListingAreNotUsed() async throws {
        let transport = Scripted(), reader = FeedReader()
        transport.answers = [answer("r1", [card("a", "A")]), answer("r3", since: "r2", [card("b", "B")]),
                             answer("r3", [card("a", "A"), card("b", "B")])]
        _ = try await reader.read(HerdrClient(transport: transport))
        let whole = try await reader.read(HerdrClient(transport: transport))
        XCTAssertEqual(cards(whole).keys.sorted(), ["a", "b"])
        XCTAssertEqual(transport.asked.last, "feed.list_since")
        // And when that is no whole listing either, the reading fails and nothing is lost.
        transport.answers = [answer("r5", since: "r4", []), answer("r5", since: "r4", []), answer("r3", since: "r3", [])]
        do { _ = try await reader.read(HerdrClient(transport: transport)); XCTFail("no error") } catch {}
        let after = try await reader.read(HerdrClient(transport: transport))
        XCTAssertEqual(after?.cards, whole?.cards)
    }

    func testAnOlderHerdrServesItsList() async throws {
        let transport = Scripted(), reader = FeedReader()
        let list = #"{"id":"ID","result":{"type":"feed_list","cards":[\#(card("a", "A"))]}}"#
        transport.answers = [unknown, list, list]
        for _ in 0..<2 {
            let listing = try await reader.read(HerdrClient(transport: transport))
            XCTAssertEqual(cards(listing).keys.sorted(), ["a"])
        }
        XCTAssertEqual(transport.asked, ["feed.list_since", "feed.list", "feed.list"], "not asked for the changes every time")
    }

    func testAFailedReadingLosesNothing() async throws {
        let transport = Scripted(), client = HerdrClient(transport: transport), reader = FeedReader()
        transport.answers = [answer("r1", [card("a", "A")]), #"{"id":"ID","error":{"code":"busy","message":"busy"}}"#,
                             answer("r2", since: "r1", [card("b", "B")])]
        _ = try await reader.read(client)
        do { _ = try await reader.read(client); XCTFail("no error") } catch {}
        let after = try await reader.read(client)
        XCTAssertEqual(cards(after).keys.sorted(), ["a", "b"])
    }
}
