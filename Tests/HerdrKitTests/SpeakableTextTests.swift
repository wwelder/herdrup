import XCTest
@testable import HerdrKit

final class SpeakableTextTests: XCTestCase {
    func testOnlyTheProseIsRead() {
        let reply = """
        ## Done
        PR **#40** is merged: see [the PR](https://github.com/wwelder/herdrup/pull/40).
        ```swift
        let x = 1
        ```
        | build | number |
        |---|---|
        - Mac `20261215185724` uploaded
        1. 已经合并，https://example.com 可以看。
        """
        XCTAssertEqual(SpeakableText.from(reply),
                       "Done\nPR #40 is merged: see the PR.\nMac 20261215185724 uploaded\n已经合并， 可以看。")
    }

    func testTheTextRightAfterALinkIsRead() {
        XCTAssertEqual(SpeakableText.from("交互页 http://box:8653/），底层也已跑通"), "交互页 ），底层也已跑通")
    }

    func testTablesWithoutOuterPipesAndCodeInOtherFencesAreNotRead() {
        let reply = """
        Status | Result
        --- | ---
        build | green

        ~~~
        ```swift
        let secret = 1
        ```
        ~~~
        Done.
        """
        XCTAssertEqual(SpeakableText.from(reply), "Done.")
    }

    func testALongReplyIsCutAtASentenceEnd() {
        let reply = String(repeating: "This sentence is ten. ", count: 100)
        let spoken = SpeakableText.from(reply, limit: 100)
        XCTAssertTrue(spoken.hasSuffix("."), spoken)
        XCTAssertLessThanOrEqual(spoken.count, 100)
        XCTAssertEqual(SpeakableText.from(String(repeating: "x", count: 30), limit: 10), "xxxxxxxxxx…")
    }
}
