#if canImport(UniformTypeIdentifiers)
import XCTest
import UniformTypeIdentifiers
@testable import HerdrKit

/// The corpus: what real copies put on the pasteboard, item by item, types in the source's
/// order, and the type the composer must stage (nil: the item pastes as text or not at all).
/// "ipad" rows were recorded on the iPad simulator (iOS 26) with HerdrUp's DEBUG logger
/// (`HERDR_DEBUG_PASTEBOARD_LOG`); "review" rows are the items #53's review rounds named,
/// with the types macOS and iOS declare for them.
final class PastedTypesTests: XCTestCase {
    private let finode = PastedTypes.filesItem
    private let selection = ["iOS rich content paste pasteboard type", "Apple Web Archive pasteboard type",
                             "com.apple.webarchive", "public.html", "public.utf8-plain-text",
                             "com.apple.WebKit.custom-pasteboard-data", "com.apple.flat-rtfd", "public.rtf"]

    private var corpus: [(source: String, item: String, types: [String], file: String?)] {
        [
            ("ipad", "Safari: Copy Link", ["public.url", "public.utf8-plain-text"], nil),
            ("ipad", "Safari: Copy on an image", ["public.png", "public.url"], "public.png"),
            ("ipad", "Safari: Copy Link on a PDF link", ["public.url", "public.utf8-plain-text"], nil),
            ("ipad", "Safari: a text selection", selection, nil),
            ("ipad", "Safari: Share, Copy", ["public.url"], nil),
            ("ipad", "Photos: Copy", ["public.jpeg", "com.apple.mobileslideshow.asset.localidentifier"], "public.jpeg"),
            ("ipad", "Files: a PDF", [finode, "com.adobe.pdf"], "com.adobe.pdf"),
            ("ipad", "Files: a PNG", [finode, "public.png"], "public.png"),
            ("ipad", "Files: a ZIP", [finode, "public.zip-archive"], "public.zip-archive"),
            ("ipad", "Files: a Word document", [finode, "org.openxmlformats.wordprocessingml.document"],
             "org.openxmlformats.wordprocessingml.document"),
            ("ipad", "Files: a font", [finode, "public.truetype-ttf-font"], "public.truetype-ttf-font"),
            ("ipad", "Files: a binary plist", [finode, "com.apple.property-list"], "com.apple.property-list"),
            ("ipad", "Files: a text file", [finode, "public.plain-text"], "public.plain-text"),
            ("ipad", "Files: a JSON file", [finode, "public.json"], "public.json"),
            ("ipad", "Files: a file of a type no app declares", [finode, "dyn.ah62d4rv4ge81u8p4"], "dyn.ah62d4rv4ge81u8p4"),
            ("ipad", "Files: an RTF file", [finode, "public.rtf"], "public.rtf"),
            ("ipad", "Files: an HTML file, with its rich-text forms",
             [finode, "public.html", "com.apple.flat-rtfd", "public.rtf", "public.utf8-plain-text"], "public.html"),
            ("ipad", "Files: a folder", ["com.apple.DocumentManager.FINode.Location", "com.apple.uikit.useractivity",
                                         "public.folder"], nil),
            ("review", "a link with its title and LinkPresentation metadata",
             ["public.url", "public.url-name", "com.apple.linkpresentation.metadata", "public.utf8-plain-text"], nil),
            ("review", "a Safari bookmark beside its link", ["com.apple.safari.bookmark", "public.url"], nil),
            ("review", "an image behind link metadata",
             ["com.apple.linkpresentation.metadata", "public.png", "public.url"], "public.png"),
            ("review", "a Mac text selection",
             ["com.apple.cocoa.pasteboard.multiple-text-selection", "public.rtf", "public.utf8-plain-text"], nil),
            ("review", "a Finder copy: file url, path, icon",
             ["public.file-url", "public.utf8-plain-text", "com.apple.icns"], "public.file-url"),
            ("review", "a document beside its icon", ["com.apple.icns", "com.adobe.pdf"], "com.adobe.pdf"),
            ("review", "a PDF with its source URL", ["com.adobe.pdf", "public.url"], "com.adobe.pdf"),
            ("review", "an archive with its source URL", ["public.zip-archive", "public.url"], "public.zip-archive"),
            ("review", "an Office spreadsheet", ["org.openxmlformats.spreadsheetml.sheet"],
             "org.openxmlformats.spreadsheetml.sheet"),
            ("review", "an OpenType font", ["public.opentype-font"], "public.opentype-font"),
            ("review", "a binary plist", ["com.apple.binary-property-list"], "com.apple.binary-property-list"),
            ("review", "a 3D model", ["com.pixar.universal-scene-description-mobile"],
             "com.pixar.universal-scene-description-mobile"),
            ("review", "a file of a type no app declares", ["dyn.ah62d4rv4ge80e5pe"], "dyn.ah62d4rv4ge80e5pe"),
            ("review", "a movie with its thumbnail", ["public.movie", "public.png"], "public.movie"),
            ("review", "audio beside its title as text", ["public.audio", "public.utf8-plain-text"], "public.audio"),
            ("review", "an image of an abstract type beside its link", ["public.image", "public.url"], "public.image"),
            ("review", "a camera raw with its preview", ["public.camera-raw-image", "public.jpeg"], "public.camera-raw-image"),
            ("review", "a video with its link", ["public.video", "public.url"], "public.video"),
            ("review", "Files' mark after a preview", ["public.png", finode, "com.adobe.pdf"], "com.adobe.pdf"),
            ("review", "Files' mark after a link", ["public.url", finode, "public.plain-text"], "public.plain-text"),
            ("review", "a TrueType font with a preview", ["public.truetype-font", "public.png"], "public.truetype-font"),
            ("review", "a font with its link", ["public.font", "public.url"], "public.font"),
            ("review", "an OpenDocument file with its link", ["org.oasis-open.opendocument", "public.url"],
             "org.oasis-open.opendocument"),
            ("review", "a Unix executable with its path", ["public.unix-executable", "public.utf8-plain-text"],
             "public.unix-executable"),
            ("review", "a package", ["com.apple.package", "public.url"], "com.apple.package"),
            ("review", "bare data, nothing else", ["public.data"], "public.data"),
            ("review", "bare data beside text", ["public.data", "public.utf8-plain-text"], nil),
            ("review", "a contact card", ["public.vcard", "public.utf8-plain-text"], nil),
        ]
    }

    func testTheCorpus() {
        for row in corpus {
            XCTAssertEqual(PastedTypes.fileType(row.types)?.identifier, row.file, "\(row.source): \(row.item)")
        }
    }

    /// Auxiliary data never outranks a file, whichever comes first.
    func testAuxiliaryDataNeverOutranksAFormat() {
        let aux = ["public.url-name", "com.apple.linkpresentation.metadata",
                   "com.apple.cocoa.pasteboard.multiple-text-selection", "public.data"]
        for a in aux {
            for format in ["public.png", "com.adobe.pdf", "public.zip-archive"] {
                XCTAssertEqual(PastedTypes.fileType([a, format])?.identifier, format, a)
                XCTAssertFalse(PastedTypes.isAttachment(UTType(a)!), a)
            }
        }
    }
}
#endif
