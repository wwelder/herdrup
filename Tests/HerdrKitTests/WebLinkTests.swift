import XCTest
@testable import HerdrKit

final class WebLinkTests: XCTestCase {
    private func links(_ text: String) -> [String] {
        WebLink.matches(in: text).map { String(text[$0.range]) }
    }

    /// The reported sentence: the link took "），底层" with it.
    func testALinkEndsBeforeFullWidthPunctuation() {
        let text = "已完成全部 4 处桌面+手机高清设计稿（已附 6 张图 + 交互页 http://box:8653/），底层 /api/status也已跑通"
        XCTAssertEqual(links(text), ["http://box:8653/"])
        XCTAssertEqual(WebLink.matches(in: text).first?.url, URL(string: "http://box:8653/"))
        for mark in "（）、。，；：！？【】《》「」『』“”‘’…—　" {
            XCTAssertEqual(links("见http://box:8653/a\(mark)底层"), ["http://box:8653/a"], "\(mark)")
        }
    }

    func testALinkEndsBeforeCJKText() {
        XCTAssertEqual(links("看http://box:8642/replay3.mp4这个视频"), ["http://box:8642/replay3.mp4"])
        XCTAssertEqual(links("http://box:8642한국어 http://box:8642ひらがな"), ["http://box:8642", "http://box:8642"])
    }

    func testSeveralLinksInOneSentence() {
        XCTAssertEqual(links("先看https://a.com/x?y=1&z=%E4%B8%AD#top，再看http://b:80/；最后 www.c.org/d。"),
                       ["https://a.com/x?y=1&z=%E4%B8%AD#top", "http://b:80/", "www.c.org/d"])
        XCTAssertEqual(WebLink.matches(in: "www.c.org/d。").first?.url, URL(string: "http://www.c.org/d"))
    }

    func testTrailingASCIIPunctuationIsTheSentences() {
        for tail in [".", ",", ";", ":", "!", "?", ")", "]", "}", ">", "\"", "'", ").", "),", ")。", "**", "...", "),then"] {
            XCTAssertEqual(links("(see http://box:8653/a\(tail)"), ["http://box:8653/a"], tail)
        }
    }

    func testBalancedBracketsStay() {
        let wiki = "https://en.wikipedia.org/wiki/Foo_(bar)"
        for text in [wiki, "(\(wiki))", "（\(wiki)）", "\(wiki).", "\(wiki)，后面"] {
            XCTAssertEqual(links(text), [wiki], text)
        }
        XCTAssertEqual(links("http://[::1]:8080/x"), ["http://[::1]:8080/x"])
    }

    func testMarkdownSourceKeepsBothAddresses() {
        XCTAssertEqual(links("[页面](https://a.com/b)，"), ["https://a.com/b"])
        XCTAssertEqual(links("[https://a.com](https://b.com/c)"), ["https://a.com", "https://b.com/c"])
    }

    func testNotLinks() {
        for text in ["http://", "https://，", "/api/status", "www.", "xhttp://a", "me@www.a.com", "ftp://a.com"] {
            XCTAssertEqual(links(text), [], text)
        }
    }

    func testAnAutolinkIsToldFromAnAuthorsLink() {
        let long = "http://box:8653/），底层"
        XCTAssertTrue(WebLink.isAutolink(long, to: URL(string: "http://box:8653/%EF%BC%89%EF%BC%8C%E5%BA%95%E5%B1%82")!))
        XCTAssertTrue(WebLink.isAutolink("www.a.com", to: URL(string: "http://www.a.com")!))
        XCTAssertFalse(WebLink.isAutolink("https://a.com", to: URL(string: "https://b.com")!))
        XCTAssertFalse(WebLink.isAutolink("页面", to: URL(string: "https://b.com")!))
    }

    func testOnlyWebPagesOpenInTheApp() {
        XCTAssertTrue(WebLink.isWebPage(URL(string: "HTTP://box:8653/")!))
        for other in ["mailto:a@b.com", "herdrup://feed", "tel:1", "app-settings:", "http:"] {
            XCTAssertFalse(WebLink.isWebPage(URL(string: other)!), other)
        }
    }
}
