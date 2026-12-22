import UIKit
import XCTest
import HerdrKit
@testable import Herdr

/// Opening a pane at a new width makes some agents reprint their whole transcript: a quick
/// redraw at the new size, then ~0.5 s later `ESC[2J ESC[3J ESC[H` and every line again from
/// the first (agy does, as a captured `pane.stream` shows). The reader must not watch that
/// scroll from the top down to the tail: the frame on screen covers it until it has landed,
/// at the tail. A reader scrolled into history is neither covered nor moved.
@MainActor
final class TerminalReprintTests: XCTestCase {
    private typealias Coordinator = LiveTerminalView.Coordinator

    func testAReprintAfterAResizeIsCoveredAndLandsAtTheTail() async throws {
        let (pane, view, surface, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }
        XCTAssertTrue(atTail(view), "the pane opens at its tail")
        let installs = surface.coverInstallCount

        pane.data("\u{1b}[2J\u{1b}[3J\u{1b}[H")
        try await waitUntil("the wipe put the frame on screen over the terminal") { surface.isCovered }
        XCTAssertEqual(surface.coverInstallCount, installs + 1)
        // The reprint streams in from its first line over several chunks: still covered.
        pane.data("\u{1b}[?2026h" + reprintRows(0..<100))
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(surface.isCovered, "the top of the transcript must not show")
        pane.data(reprintRows(100..<200))
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(surface.isCovered, "the transcript must not be seen scrolling past")
        pane.data(reprintRows(200..<300) + "> composer\u{1b}[?2026l")

        try await waitUntil("the end of the reprint's batch took the cover off") { !surface.isCovered }
        XCTAssertLessThan(surface.lastCoverMilliseconds, 900, "revealed when the batch ended, not at the deadline")
        XCTAssertTrue(atTail(view), "revealed at the tail")
        XCTAssertTrue(screen(view).contains("REPRINT row 299"), "the newest output is on screen")
    }

    /// SwiftTerm ends a batch by itself after 1 s; the cover used to come off then, with most of
    /// a long transcript still to run past.
    func testAReprintLongerThanSwiftTermsBatchLimitStaysCoveredToItsEnd() async throws {
        let (pane, view, surface, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }

        pane.data("\u{1b}[2J\u{1b}[3J\u{1b}[H\u{1b}[?2026h")
        try await waitUntil("the wipe put the frame on screen over the terminal") { surface.isCovered }
        for part in 0..<16 {
            pane.data(reprintRows(part * 20..<part * 20 + 20))
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(surface.isCovered, "the transcript was seen scrolling past at part \(part)")
        }
        pane.data("> composer\u{1b}[?2026l")
        try await waitUntil("the end of the reprint took the cover off", timeout: 2) { !surface.isCovered }
        XCTAssertTrue(atTail(view), "revealed at the tail")
        XCTAssertTrue(screen(view).contains("REPRINT row 319"), "the newest output is on screen")
    }

    /// agy wipes its screen down to the prompt at once and reprints only 0.2 to 1.6 s later. The
    /// pane was shown in between: its prompt on top and the rest blank.
    func testAnEmptiedScreenIsNotShownBeforeItsReprint() async throws {
        let (pane, view, surface, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }

        let rows = Int(surface.bounds.height / view.cellSize.height)
        pane.send(#"{"stream":"pane.bytes","frame":"resize","seq":1,"epoch":7,"cols":50,"rows":\#(rows)}"#)
        pane.data("\u{1b}[?2026h\u{1b}[H\u{1b}[J> composer\r\n? for shortcuts\u{1b}[?2026l")
        try await waitUntil("the emptied screen landed") { !self.screen(view).contains("REDRAW") }
        for _ in 0..<16 {
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(surface.isCovered, "the emptied screen was shown")
        }
        pane.data("\u{1b}[2J\u{1b}[3J\u{1b}[H")
        pane.data("\u{1b}[?2026h" + reprintRows(0..<100) + "> composer\u{1b}[?2026l")
        try await waitUntil("the end of the reprint took the cover off", timeout: 2) { !surface.isCovered }
        XCTAssertTrue(atTail(view), "revealed at the tail")
        XCTAssertLessThan(blankBelow(view, in: surface), 2 * view.cellSize.height)
    }

    /// An agent that empties its screen and prints nothing more is still shown soon.
    func testAnEmptiedScreenWithNoReprintIsShown() async throws {
        let (pane, view, surface, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }

        pane.send(#"{"stream":"pane.bytes","frame":"resize","seq":1,"epoch":7,"cols":50,"rows":38}"#)
        pane.data("\u{1b}[?2026h\u{1b}[H\u{1b}[J> composer\u{1b}[?2026l")
        try await waitUntil("the emptied screen landed") { !self.screen(view).contains("REDRAW") }
        try await waitUntil("the wait ended", timeout: 4) { !surface.isCovered }
    }

    /// A transcript shorter than the pane rests on the bottom edge, and becomes an ordinary
    /// full screen as it grows.
    func testAShortTranscriptEndsAtTheBottomOfThePane() async throws {
        let (pane, view, surface, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }
        let rows = Int(surface.bounds.height / view.cellSize.height)
        pane.send(#"{"stream":"pane.bytes","frame":"resize","seq":1,"epoch":7,"cols":50,"rows":\#(rows)}"#)
        pane.data("\u{1b}[2J\u{1b}[3J\u{1b}[H\u{1b}[?2026h" + reprintRows(0..<8) + "> composer\u{1b}[?2026l")
        try await waitUntil("the short transcript is shown", timeout: 4) {
            !surface.isCovered && self.screen(view).contains("REPRINT row 7")
        }
        XCTAssertLessThan(blankBelow(view, in: surface), 2 * view.cellSize.height, "blank under the prompt")
        XCTAssertGreaterThan(view.frame.minY, 0)

        coordinator.setForeground(false)
        coordinator.setForeground(true)
        XCTAssertLessThan(blankBelow(view, in: surface), 2 * view.cellSize.height, "blank after a switch")

        pane.data("\r\n" + reprintRows(8..<100) + "> composer")
        try await waitUntil("it grew past the pane") { self.screen(view).contains("REPRINT row 99") }
        XCTAssertEqual(view.frame, surface.bounds, "a full screen fills the pane")
        XCTAssertTrue(atTail(view))
    }

    /// agy's answer to a resize, as recorded from its `pane.stream`: the screen wiped down to the
    /// one status line, on top, with the scrollback still above it. It must read as the last page
    /// with that line at the bottom, not as one line over a blank pane.
    func testAScreenWipedUnderItsHistoryShowsTheLastPage() async throws {
        let (pane, view, surface, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }
        let rows = Int(surface.bounds.height / view.cellSize.height)
        pane.send(#"{"stream":"pane.bytes","frame":"resize","seq":1,"epoch":7,"cols":50,"rows":\#(rows)}"#)
        pane.data("\r\n" + reprintRows(0..<100))
        pane.data("\u{1b}[?2026h\u{1b}[H\u{1b}[J? for shortcuts\u{1b}[?2026l")
        try await waitUntil("the wiped screen is shown", timeout: 4) {
            !surface.isCovered && self.screen(view).contains("? for shortcuts")
        }
        XCTAssertGreaterThan(view.getTerminal().historyRows, rows)
        assertLastPage(view, in: surface, endsWith: "? for shortcuts", "wiped-under-history")

        // Scrolling up from there starts at the page on screen, and Latest comes back to it.
        let rest = view.contentOffset.y
        view.scrollTo(row: 5)
        XCTAssertFalse(atTail(view))
        view.scrollTo(row: Int.max)
        XCTAssertEqual(view.contentOffset.y, rest, accuracy: 1)
    }

    /// Opening an agent takes its size and its stream at once, so the keyframe can be the wiped
    /// screen itself, already at this pane's grid: no resize follows and nothing covers it.
    func testAKeyframeOfAWipedScreenShowsTheLastPage() async throws {
        let (_, view, surface, coordinator, window) = mount(screen: "? for shortcuts", atPaneGrid: true)
        defer { coordinator.stop(dismantling: true); window.isHidden = true }
        try await waitUntil("the keyframe was seeded") { self.screen(view).contains("? for shortcuts") }
        try await waitUntil("nothing covers it", timeout: 4) { !surface.isCovered }
        assertLastPage(view, in: surface, endsWith: "? for shortcuts", "wiped-keyframe")
    }

    /// Another, larger viewer's grid is taller than this pane: its bottom is what shows.
    func testAGridTallerThanThePaneShowsItsBottom() async throws {
        let (pane, view, surface, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }
        let rows = Int(surface.bounds.height / view.cellSize.height) + 20
        pane.send(#"{"stream":"pane.bytes","frame":"resize","seq":1,"epoch":7,"cols":120,"rows":\#(rows)}"#)
        pane.data("\u{1b}[?2026h\r\n" + reprintRows(0..<150) + "> composer\u{1b}[?2026l")
        try await waitUntil("the tall grid is shown", timeout: 6) {
            !surface.isCovered && self.screen(view).contains("> composer")
        }
        assertLastPage(view, in: surface, endsWith: "> composer", "taller-grid")
    }

    /// Between the wipe and the transcript agy draws its prompt alone, in a batch of its own,
    /// however long after the resize that is. The end of that batch is not the reprint's.
    func testThePromptAloneAfterTheWipeIsNotTheReprint() async throws {
        let (pane, view, surface, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }
        let rows = Int(surface.bounds.height / view.cellSize.height)
        pane.send(#"{"stream":"pane.bytes","frame":"resize","seq":1,"epoch":7,"cols":50,"rows":\#(rows)}"#)
        pane.data("\u{1b}[?2026h\u{1b}[H\u{1b}[J? for shortcuts\u{1b}[?2026l")
        try await Task.sleep(nanoseconds: 2_300_000_000)
        XCTAssertTrue(surface.isCovered)
        pane.data("\u{1b}[2J\u{1b}[3J\u{1b}[H")
        pane.data("\u{1b}[?2026h\u{1b}[J? for shortcuts\r\u{1b}[?2026l")
        for _ in 0..<8 {
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(surface.isCovered, "the prompt alone was shown")
        }
        pane.data("\u{1b}[?2026h" + reprintRows(0..<100) + "? for shortcuts\u{1b}[?2026l")
        try await waitUntil("the transcript took the cover off", timeout: 2) { !surface.isCovered }
        assertLastPage(view, in: surface, endsWith: "? for shortcuts", "after-reprint")
    }

    /// Output that never lets up cannot hold the cover past the reprint's ceiling.
    func testAReprintThatNeverEndsIsRevealedAtItsCeiling() async throws {
        let (pane, _, surface, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }

        pane.data("\u{1b}[2J\u{1b}[3J\u{1b}[H\u{1b}[?2026h")
        try await waitUntil("the wipe put the frame on screen over the terminal") { surface.isCovered }
        let wiped = Date()
        var row = 0
        while surface.isCovered, Date().timeIntervalSince(wiped) < 9 {
            pane.data(reprintRows(row..<row + 1))
            row += 1
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertFalse(surface.isCovered, "steady output held the cover past its ceiling")
        XCTAssertGreaterThan(Date().timeIntervalSince(wiped), 5, "revealed in the middle of the reprint")
    }

    /// Shown just after the last output of a reprint without a batch: nothing more comes to end
    /// the cover, which must not wait for a ceiling.
    func testAPaneShownAsItsReprintStopsIsRevealedSoon() async throws {
        let (pane, view, surface, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }
        coordinator.setForeground(false)
        pane.data("\u{1b}[2J\u{1b}[3J\u{1b}[H" + reprintRows(0..<100) + "> composer")
        try await waitUntil("the reprint landed while hidden") { screen(view).contains("REPRINT row 99") }
        coordinator.setForeground(true)
        try await waitUntil("the cover came off", timeout: 2.5) { !surface.isCovered }
        XCTAssertTrue(atTail(view))
    }

    /// The keyframe is laid out for another screen: it is not shown until this pane's size is in.
    func testAPaneOpensCoveredUntilItsOwnSizeIsApplied() async throws {
        let (_, view, surface, coordinator, window) = mount()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }
        try await waitUntil("the keyframe was seeded") { self.screen(view).contains("SCREEN row 23") }
        XCTAssertTrue(surface.isCovered, "the other screen's grid showed")
        try await waitUntil("the opening cover came off", timeout: 3) { !surface.isCovered }
        XCTAssertTrue(atTail(view), "the pane opens at its tail")
    }

    /// Switching away and back: a pane that follows its tail is at the tail in the very pass
    /// that shows it, and one the reader scrolled up stays where they left it.
    func testSwitchingBackKeepsTheTailAndTheReadersPlace() async throws {
        let (pane, view, _, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }

        coordinator.setForeground(false)
        pane.data((0..<50).map { "\r\nHIDDEN row \($0)" }.joined())
        try await waitUntil("output grew while the pane was hidden") { screen(view).contains("HIDDEN row 49") }
        coordinator.setForeground(true)
        XCTAssertTrue(atTail(view), "the pane was shown away from its tail")

        view.scrollTo(row: 5)
        try await waitUntil("the reader scrolled up") { !atTail(view) }
        let place = view.getTerminal().buffer.yDisp
        coordinator.setForeground(false)
        coordinator.setForeground(true)
        let height = view.contentSize.height
        pane.data("\r\nLATER row")
        try await waitUntil("more output came") { view.contentSize.height > height }
        XCTAssertEqual(view.getTerminal().buffer.yDisp, place, "the reader was moved")
        XCTAssertFalse(atTail(view))
    }

    func testAReaderScrolledIntoHistoryIsNotCoveredOrMoved() async throws {
        let (pane, view, surface, coordinator, window) = try await openResizedPane()
        defer { coordinator.stop(dismantling: true); window.isHidden = true }
        view.scrollTo(row: 0)
        try await waitUntil("the reader scrolled up") { !atTail(view) }
        let installs = surface.coverInstallCount

        pane.data("\u{1b}[2J\u{1b}[3J\u{1b}[H")
        pane.data("\u{1b}[?2026h" + reprintRows(0..<300) + "> composer\u{1b}[?2026l")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(surface.coverInstallCount, installs, "nothing covers a reader in history")
        XCTAssertFalse(atTail(view), "the reader is not pulled to the tail")
    }

    // MARK: -

    /// A pane seeded with history, then resized by the server and redrawn at once by its agent,
    /// with that resize's cover off again: the state a reprint ~0.5 s later finds.
    private func openResizedPane() async throws -> (ScriptedPane, LiveTerminalView.ReadOnlyTerminalView,
                                                    LiveTerminalView.TerminalSurfaceView, Coordinator, UIWindow) {
        let (pane, view, surface, coordinator, window) = mount()

        try await waitUntil("the keyframe was seeded") { self.screen(view).contains("SCREEN row 23") }
        // Let the mount's own size claim settle and any cover it raised come off.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try await waitUntil("the mount's cover came off") { !surface.isCovered }

        pane.send(#"{"stream":"pane.bytes","frame":"resize","seq":1,"epoch":7,"cols":60,"rows":24}"#)
        pane.data("\u{1b}[?2026h\u{1b}[23A\u{1b}[J"
            + (0..<23).map { "REDRAW row \($0)" }.joined(separator: "\r\n") + "\u{1b}[?2026l")
        try await waitUntil("the agent's quick redraw landed") { self.screen(view).contains("REDRAW row 22") }
        try await Task.sleep(nanoseconds: 400_000_000)
        try await waitUntil("the resize's cover came off") { !surface.isCovered }
        return (pane, view, surface, coordinator, window)
    }

    private func mount(screen: String? = nil, atPaneGrid: Bool = false) -> (ScriptedPane, LiveTerminalView.ReadOnlyTerminalView,
                             LiveTerminalView.TerminalSurfaceView, Coordinator, UIWindow) {
        let view = LiveTerminalView.ReadOnlyTerminalView(
            frame: CGRect(x: 0, y: 0, width: 400, height: 600), font: nil)
        var transport = ScriptedTransport()
        if let screen { transport.screen = screen }
        if atPaneGrid {
            transport.cols = Int(400 / view.cellSize.width)
            transport.rows = Int(600 / view.cellSize.height)
        }
        let coordinator = Coordinator(client: .init(transport: transport), paneID: "w1:p1", geometryKey: "w1:p1")
        let surface = LiveTerminalView.TerminalSurfaceView(terminal: view)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 400, height: 600)
        surface.frame = window.bounds
        window.addSubview(surface)
        window.isHidden = false
        coordinator.attach(surface)
        // The pane's own fit is known before the stream answers, as in the app.
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        view.layoutIfNeeded()
        return (transport.pane, view, surface, coordinator, window)
    }

    private func reprintRows(_ rows: Range<Int>) -> String {
        rows.map { "REPRINT row \($0)\r\n" }.joined()
    }

    private func atTail(_ view: LiveTerminalView.ReadOnlyTerminalView) -> Bool {
        view.contentOffset.y >= view.contentSize.height - view.bounds.height - view.cellSize.height / 2
    }

    /// What the reader sees: every row of the pane has text down to `last`, on its bottom edge.
    private func assertLastPage(_ view: LiveTerminalView.ReadOnlyTerminalView,
                                in surface: LiveTerminalView.TerminalSurfaceView, endsWith last: String,
                                _ name: String, line: UInt = #line) {
        let shot = XCTAttachment(image: UIGraphicsImageRenderer(bounds: surface.bounds).image { _ in
            surface.drawHierarchy(in: surface.bounds, afterScreenUpdates: true)
        })
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        let terminal = view.getTerminal(), cell = view.cellSize.height
        let top = Int((view.contentOffset.y / cell).rounded(.up))
        let page = (top..<top + Int(surface.bounds.height / cell)).map { row in
            terminal.getScrollInvariantLine(row: terminal.buffer.totalLinesTrimmed + row)?
                .translateToString(trimRight: true) ?? ""
        }
        XCTAssertEqual(view.frame, surface.bounds, line: line)
        XCTAssertTrue(page.last?.contains(last) == true, "not at the bottom: \(page)", line: line)
        XCTAssertFalse(page.contains { $0.trimmingCharacters(in: .whitespaces).isEmpty },
                       "blank rows in the last page: \(page)", line: line)
        XCTAssertLessThan(blankBelow(view, in: surface), cell, line: line)
    }

    /// The height of the pane under the last row with text.
    private func blankBelow(_ view: LiveTerminalView.ReadOnlyTerminalView,
                            in surface: LiveTerminalView.TerminalSurfaceView) -> CGFloat {
        let rows = screen(view).components(separatedBy: "\n")
        let last = (rows.lastIndex { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? -1) + 1
        let bottom = CGFloat(view.getTerminal().buffer.yDisp + last) * view.cellSize.height - view.contentOffset.y
        return surface.bounds.height - (view.frame.minY + bottom)
    }

    private func screen(_ view: LiveTerminalView.ReadOnlyTerminalView) -> String {
        let terminal = view.getTerminal()
        return (0..<terminal.rows)
            .compactMap { terminal.getLine(row: $0)?.translateToString(trimRight: true) }
            .joined(separator: "\n")
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10,
                           _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out waiting: \(what)")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// The pane's open stream, for the test to push frames into after the keyframe.
private final class ScriptedPane: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<String, Error>.Continuation?
    private var seq = 2

    func open(_ continuation: AsyncThrowingStream<String, Error>.Continuation) {
        lock.withLock { self.continuation = continuation }
    }

    func send(_ line: String) {
        _ = lock.withLock { continuation }?.yield(line)
    }

    func data(_ text: String) {
        let s: Int = lock.withLock { seq += 1; return seq }
        send(#"{"stream":"pane.bytes","frame":"data","seq":\#(s),"epoch":7,"data_b64":"\#(Data(text.utf8).base64EncodedString())"}"#)
    }
}

/// A current server: the keyframe carries 200 rows of history above a full 80x24 screen.
private struct ScriptedTransport: HerdrTransport {
    let pane = ScriptedPane()
    var screen = (0..<24).map { "SCREEN row \($0)" }.joined(separator: "\r\n")
    var cols = 80, rows = 24

    func roundTrip(_ requestLine: String) async throws -> String {
        if requestLine.contains("pane.set_pty_size") { return MockWireFixtures.panePtySize }
        return #"{"id":"mock","error":{"code":"unknown_method","message":"not scripted"}}"#
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        guard requestLine.contains("pane.stream") else {
            return AsyncThrowingStream { $0.finish(throwing: TransportError.closedBeforeResponse) }
        }
        let pane = pane, screen = screen, cols = cols, rows = rows
        return AsyncThrowingStream { continuation in
            continuation.yield(MockWireFixtures.paneStreamAck)
            let history = (0..<200).map { "HISTORY row \($0)\r\n" }.joined()
            continuation.yield(#"{"stream":"pane.bytes","frame":"reset","seq":0,"epoch":7,"cols":\#(cols),"rows":\#(rows),"data_b64":"\#(Data(screen.utf8).base64EncodedString())","history_b64":"\#(Data(history.utf8).base64EncodedString())"}"#)
            let pings = MockTransport.keepAlive(continuation)
            continuation.onTermination = { _ in pings.cancel() }
            pane.open(continuation)
        }
    }
}
