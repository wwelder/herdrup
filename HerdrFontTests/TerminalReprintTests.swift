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
        let transport = ScriptedTransport()
        let coordinator = Coordinator(client: .init(transport: transport), paneID: "w1:p1", geometryKey: "w1:p1")
        let view = LiveTerminalView.ReadOnlyTerminalView(
            frame: CGRect(x: 0, y: 0, width: 400, height: 600), font: nil)
        let surface = LiveTerminalView.TerminalSurfaceView(terminal: view)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 400, height: 600)
        surface.frame = window.bounds
        window.addSubview(surface)
        window.isHidden = false
        coordinator.attach(surface)

        try await waitUntil("the keyframe was seeded") { self.screen(view).contains("SCREEN row 23") }
        // Let the mount's own size claim settle and any cover it raised come off.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try await waitUntil("the mount's cover came off") { !surface.isCovered }

        transport.pane.send(#"{"stream":"pane.bytes","frame":"resize","seq":1,"epoch":7,"cols":60,"rows":24}"#)
        transport.pane.data("\u{1b}[?2026h\u{1b}[23A\u{1b}[J"
            + (0..<23).map { "REDRAW row \($0)" }.joined(separator: "\r\n") + "\u{1b}[?2026l")
        try await waitUntil("the agent's quick redraw landed") { self.screen(view).contains("REDRAW row 22") }
        try await Task.sleep(nanoseconds: 400_000_000)
        try await waitUntil("the resize's cover came off") { !surface.isCovered }
        return (transport.pane, view, surface, coordinator, window)
    }

    private func reprintRows(_ rows: Range<Int>) -> String {
        rows.map { "REPRINT row \($0)\r\n" }.joined()
    }

    private func atTail(_ view: LiveTerminalView.ReadOnlyTerminalView) -> Bool {
        view.contentOffset.y >= view.contentSize.height - view.bounds.height - view.cellSize.height / 2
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

    func roundTrip(_ requestLine: String) async throws -> String {
        if requestLine.contains("pane.set_pty_size") { return MockWireFixtures.panePtySize }
        return #"{"id":"mock","error":{"code":"unknown_method","message":"not scripted"}}"#
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        guard requestLine.contains("pane.stream") else {
            return AsyncThrowingStream { $0.finish(throwing: TransportError.closedBeforeResponse) }
        }
        let pane = pane
        return AsyncThrowingStream { continuation in
            continuation.yield(MockWireFixtures.paneStreamAck)
            let history = (0..<200).map { "HISTORY row \($0)\r\n" }.joined()
            let screen = (0..<24).map { "SCREEN row \($0)" }.joined(separator: "\r\n")
            continuation.yield(#"{"stream":"pane.bytes","frame":"reset","seq":0,"epoch":7,"cols":80,"rows":24,"data_b64":"\#(Data(screen.utf8).base64EncodedString())","history_b64":"\#(Data(history.utf8).base64EncodedString())"}"#)
            let pings = MockTransport.keepAlive(continuation)
            continuation.onTermination = { _ in pings.cancel() }
            pane.open(continuation)
        }
    }
}
