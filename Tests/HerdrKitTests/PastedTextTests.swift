import XCTest
@testable import HerdrKit

final class PastedTextTests: XCTestCase {
    func testOnlyABareLinkLetsTheImageWin() {
        XCTAssertTrue(PastedText.isOnlyALink("https://pbs.twimg.com/media/abc.jpg?name=large"))
        XCTAssertTrue(PastedText.isOnlyALink("  http://example.com/a.png\n"))
        XCTAssertFalse(PastedText.isOnlyALink("Look at this https://example.com/a.png"))
        XCTAssertFalse(PastedText.isOnlyALink("/Users/me/Desktop/shot.png"))
        XCTAssertFalse(PastedText.isOnlyALink("plain words"))
        XCTAssertFalse(PastedText.isOnlyALink(""))
        XCTAssertFalse(PastedText.isOnlyALink(nil))
        // Not usable links.
        XCTAssertFalse(PastedText.isOnlyALink("http:status"))
        XCTAssertFalse(PastedText.isOnlyALink("https:"))
        XCTAssertFalse(PastedText.isOnlyALink("data:42"))
        XCTAssertFalse(PastedText.isOnlyALink("https://%20"))
        XCTAssertFalse(PastedText.isOnlyALink("http://[not:an:ip]"))
        XCTAssertFalse(PastedText.isOnlyALink("https://example.org:65536"))
        XCTAssertTrue(PastedText.isOnlyALink("https://cdn.example.org:8443/x.png"))
    }
}
