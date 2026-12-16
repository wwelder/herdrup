import XCTest

@testable import HerdrKit

final class ComposerDropTests: XCTestCase {
    /// Each item is decided on its own: a refused or unsupported item never takes the
    /// rest of the drop with it, and the slots bound how many files load at all.
    func testMixedDropIsSplitPerItem() {
        let plan = ComposerDrop.plan([.text, .other, .file, .file, .file, .text],
                                     room: 2, limit: 10, fileRefusal: nil, takesText: true)
        XCTAssertEqual(plan.files, [2, 3])
        XCTAssertEqual(plan.texts, [0, 5])
        XCTAssertNil(plan.refusal)
        XCTAssertEqual(ComposerDrop.note(refusal: plan.refusal, skipped: plan.skipped),
                       "Skipped: 1 over the 10-file limit; 1 item that can't be attached.")
    }

    /// A composer that cannot take files still takes the text, and says why the files stayed out.
    func testRefusedFilesKeepTheText() {
        let plan = ComposerDrop.plan([.file, .text], room: 10, limit: 10,
                                     fileRefusal: "Choose a named agent to attach files.", takesText: true)
        XCTAssertEqual(plan.files, [])
        XCTAssertEqual(plan.texts, [1])
        XCTAssertTrue(plan.takesAnything)
        XCTAssertEqual(ComposerDrop.note(refusal: plan.refusal, skipped: plan.skipped),
                       "Choose a named agent to attach files.")
    }

    /// Nothing takeable: the drop is refused up front, with its reason.
    func testNothingTakeableIsRefused() {
        let plan = ComposerDrop.plan([.text, .text], room: 10, limit: 10, fileRefusal: nil, takesText: false)
        XCTAssertFalse(plan.takesAnything)
        XCTAssertEqual(ComposerDrop.note(refusal: plan.refusal, skipped: plan.skipped + ["too large or unreadable: a.zip"]),
                       "Skipped: 2 text items during dictation; too large or unreadable: a.zip.")
        XCTAssertNil(ComposerDrop.note(refusal: nil, skipped: []))
    }
}
