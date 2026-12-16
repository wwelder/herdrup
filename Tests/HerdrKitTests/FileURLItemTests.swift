import XCTest
@testable import HerdrKit

final class FileURLItemTests: XCTestCase {
    private let file = URL(fileURLWithPath: "/tmp/report.pdf")
    private let web = URL(string: "https://example.com/report")!

    /// The URL object answers with the web link first: the exact type's data still stages
    /// the file (#53 review: in either order, both requests started together).
    func testTheFileWinsInEitherOrder() {
        let linkFirst = FileURLItem()
        XCTAssertEqual(linkFirst.offer(web), .wait)
        XCTAssertEqual(linkFirst.offer(file), .stage(file))

        let fileFirst = FileURLItem()
        XCTAssertEqual(fileFirst.offer(file), .stage(file))
        XCTAssertEqual(fileFirst.offer(file), .wait, "a second file url must not stage twice")
    }

    func testAnItemWithNoFileFailsOnceBothAnswered() {
        let item = FileURLItem()
        XCTAssertEqual(item.offer(web), .wait)
        XCTAssertEqual(item.offer(nil), .failed)
    }

    /// A pasteboard's `public.file-url` data is a property list, [string, base].
    func testThePasteboardPropertyListResolvesAgainstItsBase() throws {
        func plist(_ list: [String]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0)
        }
        XCTAssertEqual(FileURLItem.url(from: try plist([file.absoluteString, ""])), file)
        XCTAssertEqual(FileURLItem.url(from: try plist(["report.pdf", "file:///tmp/"])), file,
                       "a string relative to its base")
        XCTAssertNil(FileURLItem.url(from: try plist([web.absoluteString, ""])), "a web link is no file")
        XCTAssertEqual(FileURLItem.url(from: Data(file.absoluteString.utf8)), file, "the url's own bytes")
    }
}
