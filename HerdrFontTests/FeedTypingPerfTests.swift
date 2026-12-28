import Combine
import HerdrKit
import UIKit
import XCTest
@testable import Herdr

/// Times typing in an open card's reply, and a reading of the feed meanwhile, over a full feed
/// in the app's own window. Skipped unless asked for: build for testing with
/// `SWIFT_OPTIMIZATION_LEVEL=-O`, then `test-without-building` this class with
/// `TEST_RUNNER_HERDR_SCREENSHOT_MOCK=feed TEST_RUNNER_HERDR_MOCK_FEED_CARDS=150` set.
/// Measured on a Mac, 156 cards, median (before → after a reading stopped publishing):
/// unchanged reading 123 → 3 ms, changed reading 87 → 33 ms, keystroke 11 → 11 ms.
@MainActor
final class FeedTypingPerfTests: XCTestCase {
    /// Main-thread milliseconds between waking and going back to sleep, waits on other
    /// processes included: what a frame has to fit in.
    private final class Busy {
        private var observer: CFRunLoopObserver?
        private var began = CACurrentMediaTime()
        var total = 0.0, longest = 0.0
        init() {
            observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity([.afterWaiting, .beforeWaiting]).rawValue, true, .max) { [unowned self] _, activity in
                if activity == .afterWaiting { began = CACurrentMediaTime(); return }
                close()
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
        func open() { (total, longest, began) = (0, 0, CACurrentMediaTime()) }
        func close() {
            let ms = (CACurrentMediaTime() - began) * 1000
            total += ms; longest = max(longest, ms); began = CACurrentMediaTime()
        }
        deinit { CFRunLoopObserverInvalidate(observer) }
    }

    private func spin(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

    private func find(_ view: UIView, _ match: (UIView) -> Bool) -> UIView? {
        if match(view) { return view }
        for child in view.subviews { if let found = find(child, match) { return found } }
        return nil
    }

    private func report(_ name: String, _ ms: [Double]) {
        let sorted = ms.sorted()
        print(String(format: "PERF %@: n=%d median=%.2f p95=%.2f max=%.2f ms", name, ms.count,
                     sorted[ms.count / 2], sorted[Int(Double(ms.count - 1) * 0.95)], sorted.last ?? 0))
        fflush(stdout)
    }

    // Not `async`: a main-actor test that spins the run loop holds back the app's own tasks.
    func testTypingInAnOpenCard() throws {
        try XCTSkipUnless(ScreenshotMock.mode == .feed, "a measurement, run by hand")
        let store = FeedStore.shared
        spin(3)
        store.opening = .init(card: "fleet/q-release", generation: "g2")
        spin(3)
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        if let window = windows.first(where: \.isKeyWindow) ?? windows.first {
            let picture = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            try picture.pngData()?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("feed-typing.png"))
        }
        let field = try XCTUnwrap(windows.lazy.compactMap { self.find($0) { $0 is UITextView && ($0 as! UITextView).isEditable } }.first as? UITextView,
                                  "no reply field on screen")
        print("PERF window \(field.window?.bounds.size ?? .zero) cards \(store.entries.count)")
        fflush(stdout)
        XCTAssertTrue(field.becomeFirstResponder())
        spin(1)
        let busy = Busy()
        let keys = Int(ProcessInfo.processInfo.environment["PERF_KEYS"] ?? "") ?? 120
        var typed: [Double] = []
        for i in 0..<keys {
            busy.open()
            field.insertText(i % 12 == 11 ? " " : "a")
            spin(0.04)
            typed.append(busy.total)
        }
        report("keystroke", typed)

        var published = 0
        let watch = store.objectWillChange.sink { published += 1 }
        var readings: [Double] = []
        for _ in 0..<20 {
            busy.open()
            Task { await store.load() }
            spin(0.3)
            readings.append(busy.total)
        }
        watch.cancel()
        report("unchanged reading", readings)
        print("PERF publishes per unchanged reading: \(Double(published) / 20)")

        var idle: [Double] = []
        for _ in 0..<10 { busy.open(); spin(0.3); idle.append(busy.total) }
        report("idle", idle)

        // A message sent about another card: the feed changed, so it redraws.
        let other = try XCTUnwrap(store.threads.map(\.head).first { $0.cardID != "q-release" && store.takesDiscussion($0) })
        var changed: [Double] = []
        for i in 0..<10 {
            busy.open()
            Task { _ = await store.discuss(other, text: "change \(i)") }
            spin(0.3)
            changed.append(busy.total)
        }
        report("changed reading", changed)
        print("PERF end")
    }
}
