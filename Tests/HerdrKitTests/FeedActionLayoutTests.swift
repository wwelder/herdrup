import XCTest
@testable import HerdrKit

final class FeedActionLayoutTests: XCTestCase {
    func testDisplayWidthCountsWideCharactersTwice() {
        XCTAssertEqual(FeedActionLayout.displayWidth(""), 0)
        XCTAssertEqual(FeedActionLayout.displayWidth("Approve"), 7)
        XCTAssertEqual(FeedActionLayout.displayWidth("批准"), 4)
        XCTAssertEqual(FeedActionLayout.displayWidth("方案A：立即"), 11)  // A 1, fullwidth colon 2
        XCTAssertEqual(FeedActionLayout.displayWidth("Ship 🚀"), 7)
    }

    func testFewShortButtonsFlow() {
        XCTAssertEqual(FeedActionLayout(labels: []), .flow)
        XCTAssertEqual(FeedActionLayout(labels: ["知道了"]), .flow)
        XCTAssertEqual(FeedActionLayout(labels: ["批准", "拒绝"]), .flow)
        XCTAssertEqual(FeedActionLayout(labels: ["Approve", "Reject"]), .flow)
        XCTAssertEqual(FeedActionLayout(labels: ["Ship 1.2.3", "等一等"]), .flow)  // mixed, 10 + 6
    }

    func testLongOrManyButtonsStack() {
        XCTAssertEqual(FeedActionLayout(labels: ["方案A：立即全量切4步（推荐）", "方案B：小流量灰度观察24小时"]), .stacked)
        XCTAssertEqual(FeedActionLayout(labels: ["批准", "拒绝", "稍后"]), .stacked)
        XCTAssertEqual(FeedActionLayout(labels: ["Merge and upload both builds"]), .stacked)
        XCTAssertEqual(FeedActionLayout(labels: ["一二三四五六七八九十"]), .stacked)  // 20 wide
        XCTAssertEqual(FeedActionLayout(labels: ["一二三四五六七八九"]), .flow)       // 18 wide
        // Each short, together too wide for one row: 14 + 14.
        XCTAssertEqual(FeedActionLayout(labels: ["Upload iOS now", "Wait for Mac 1"]), .stacked)
        XCTAssertEqual(FeedActionLayout(labels: ["OK\nnow"]), .stacked)  // a line break of its own
    }
}
