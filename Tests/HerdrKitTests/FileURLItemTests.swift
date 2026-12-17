import XCTest
@testable import HerdrKit

final class FileURLItemTests: XCTestCase {
    private let file = URL(fileURLWithPath: "/tmp/report.pdf")
    private let other = URL(fileURLWithPath: "/tmp/scoped/report.pdf")
    private let web = URL(string: "https://example.com/report")!

    /// Stages "ok:<path>" for a readable url, "failed:<path>" for one that is not.
    private func item(readable: Set<URL>) -> (FileURLItem<String>, () -> [String?], (URL) -> String) {
        var results: [String?] = []
        let item = FileURLItem<String>(succeeded: { $0.hasPrefix("ok") }, done: { results.append($0) })
        return (item, { results }, { readable.contains($0) ? "ok:\($0.path)" : "failed:\($0.path)" })
    }

    /// The URL object answers with the web link: the exact type's data still stages the file,
    /// in either order (#53 review: both requests start together).
    func testTheFileStagesInEitherOrder() {
        for order in [[web, file], [file, web]] {
            let (item, results, stage) = item(readable: [file])
            for url in order { item.offer(url, stage: stage) }
            XCTAssertEqual(results(), ["ok:/tmp/report.pdf"], "order \(order)")
        }
    }

    /// The first file url can fail to copy (an unscoped url from the data) while the other
    /// answer's url is readable: that one stages, and done is called once (#53 review).
    func testAFailedStagingLeavesTheOtherAnswerToSucceed() {
        let (item, results, stage) = item(readable: [other])
        item.offer(file, stage: stage)
        XCTAssertEqual(results(), [], "a failure is not final while another answer is out")
        item.offer(other, stage: stage)
        XCTAssertEqual(results(), ["ok:/tmp/scoped/report.pdf"])

        let (both, bothResults, failing) = self.item(readable: [])
        both.offer(file, stage: failing)
        both.offer(other, stage: failing)
        XCTAssertEqual(bothResults(), ["failed:/tmp/scoped/report.pdf"], "the last failure, once")

        let (none, noneResults, unused) = self.item(readable: [file])
        none.offer(web, stage: unused)
        none.offer(nil, stage: unused)
        XCTAssertEqual(noneResults(), [nil], "no file named: nil, once")
    }

    /// A pasteboard's `public.file-url` data is a property list, [string, base].
    func testThePasteboardPropertyListResolvesAgainstItsBase() throws {
        func plist(_ list: [String]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0)
        }
        XCTAssertEqual(FileURLData.url(from: try plist([file.absoluteString, ""])), file)
        XCTAssertEqual(FileURLData.url(from: try plist(["report.pdf", "file:///tmp/"])), file,
                       "a string relative to its base")
        XCTAssertNil(FileURLData.url(from: try plist([web.absoluteString, ""])), "a web link is no file")
        XCTAssertEqual(FileURLData.url(from: Data(file.absoluteString.utf8)), file, "the url's own bytes")
    }

    /// A refusal that says why (a folder, a file not downloaded yet) is kept over a later
    /// generic failure of the other answer, in either order (#53 review).
    func testAnInformativeRefusalOutlivesALaterGenericFailure() {
        for refusedFirst in [true, false] {
            var results: [String?] = []
            let item = FileURLItem<String>(succeeded: { $0.hasPrefix("ok") }, informative: { $0.hasPrefix("refused") },
                                           done: { results.append($0) })
            let answers: [(URL, String)] = [(file, "refused:folder"), (other, "failed:unreadable")]
            for (url, staged) in refusedFirst ? answers : answers.reversed() { item.offer(url) { _ in staged } }
            XCTAssertEqual(results, ["refused:folder"], "refused first: \(refusedFirst)")
        }
    }
}
