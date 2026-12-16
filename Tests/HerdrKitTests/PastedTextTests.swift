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
        XCTAssertFalse(PastedText.isOnlyALink("https://example.org:9223372036854775808"))
        XCTAssertFalse(PastedText.isOnlyALink("https://256.0.0.1/a.png"))
        XCTAssertFalse(PastedText.isOnlyALink("https://" + String(repeating: "a", count: 64) + ".com"))
        XCTAssertTrue(PastedText.isOnlyALink("https://192.168.1.20/a.png"))
        XCTAssertTrue(PastedText.isOnlyALink("https://xn--bcher-kva.de/a"))
    }
}
