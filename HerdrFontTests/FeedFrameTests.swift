import HerdrKit
import UIKit
import SwiftUI
import XCTest
@testable import Herdr

/// Scrolling the Feed, opening a card and typing, each alone and while the feed is read, over a
/// feed of a busy machine's size and shape (`FeedFixture`). Prints one `PERF` line per phase, and
/// fails where the Feed is back to what made it stutter: the limits are some three times what
/// an optimised build takes, so that a debug build on a busy machine stays under them.
/// Numbers worth comparing need `SWIFT_OPTIMIZATION_LEVEL=-O`. `PERF_FEED_FILE` measures a saved
/// `feed.list` answer instead (never commit one: it is private).
@MainActor
final class FeedFrameTests: XCTestCase {
    /// The main thread's turns (waking to sleeping, layout and commit included) and the display's
    /// frames while a phase runs.
    private final class Meter: NSObject {
        private var observer: CFRunLoopObserver?
        private var link: CADisplayLink?
        private var began = CACurrentMediaTime(), last: CFTimeInterval = 0
        private(set) var turns: [Double] = [], hitch = 0.0, frames = 0, started = CACurrentMediaTime()
        var onFrame: ((Double) -> Void)?
        var onTurn: (() -> Void)?

        override init() {
            super.init()
            observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity([.afterWaiting, .beforeWaiting]).rawValue, true, .max) { [unowned self] _, activity in
                if activity == .afterWaiting { began = CACurrentMediaTime() } else { close() }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            link = CADisplayLink(target: self, selector: #selector(frame))
            link?.add(to: .main, forMode: .common)
        }
        private func close() {
            turns.append((CACurrentMediaTime() - began) * 1000)
            began = CACurrentMediaTime()
            onTurn?()
        }
        @objc private func frame(_ link: CADisplayLink) {
            let period = link.targetTimestamp - link.timestamp
            if last > 0 { hitch += max(0, link.timestamp - last - period * 1.5); frames += 1 }
            onFrame?(last > 0 ? link.timestamp - last : period)
            last = link.timestamp
        }
        func reset() { (turns, hitch, frames, last) = ([], 0, 0, 0); started = CACurrentMediaTime(); began = started }
        func finish() -> Result {
            close()
            let seconds = CACurrentMediaTime() - started
            return Result(busy: turns.reduce(0, +), longest: turns.max() ?? 0, stalls: turns.filter { $0 > 16 }.count,
                          hitch: hitch * 1000 / seconds, fps: Double(frames) / seconds)
        }
        func stop() {
            link?.invalidate()
            CFRunLoopObserverInvalidate(observer)
        }
    }
    struct Result { let busy, longest: Double; let stalls: Int; let hitch, fps: Double }

    private var window: UIWindow!
    private var meter: Meter!
    private var readings: [Data] = []
    private var nextReading = 0
    private var store: FeedStore { .shared }

    private func spin(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

    private func views<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        (view as? T).map { [$0] } ?? [] + view.subviews.flatMap { views(type, in: $0) }
    }

    private func say(_ text: String) { print("PERF " + text); fflush(stdout) }

    private func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }

    /// A reading that changed one card, as a working agent's step does; or the same again.
    private func read(changed: Bool) {
        if changed { nextReading = (nextReading + 1) % readings.count }
        FeedMock.served = readings[nextReading]
        Task { await store.load() }
    }

    private func pages() -> Int {
        func count(_ controller: UIViewController) -> Int {
            max((controller as? UINavigationController)?.viewControllers.count ?? 0, controller.children.map(count).max() ?? 0)
        }
        return window.rootViewController.map(count) ?? 0
    }

    /// `PERF_SHOTS=<folder>` keeps a picture of what each step showed.
    private func shot(_ name: String) {
        guard let folder = ProcessInfo.processInfo.environment["PERF_SHOTS"] else { return }
        let picture = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        try? picture.pngData()?.write(to: URL(fileURLWithPath: folder + "/\(name).png"))
    }

    private func scroll(_ name: String, seconds: Double = 5, reading: Bool?) throws -> Result {
        let list = try XCTUnwrap(views(UIScrollView.self, in: window).max { $0.contentSize.height < $1.contentSize.height })
        list.setContentOffset(.zero, animated: false)
        spin(0.5)
        var velocity = 3000.0
        meter.onFrame = { elapsed in
            // The distance a finger's flick covers in the time that passed: a late frame jumps.
            let end = max(0, list.contentSize.height - list.bounds.height)
            var y = list.contentOffset.y + velocity * min(elapsed, 0.1)
            if y >= end { (y, velocity) = (end, -velocity) } else if y <= 0 { (y, velocity) = (0, abs(velocity)) }
            list.contentOffset.y = y
        }
        meter.reset()
        // `PERF_STALLS=1` says where in the list each long turn was.
        var stalls: [String] = []
        if ProcessInfo.processInfo.environment["PERF_STALLS"] != nil {
            let start = CACurrentMediaTime()
            meter.onTurn = { [unowned self] in
                if let ms = self.meter.turns.last, ms > 12 { stalls.append(String(format: "%.0fms@%.1fs/y%.0f", ms, CACurrentMediaTime() - start, list.contentOffset.y)) }
            }
        }
        let end = CACurrentMediaTime() + seconds
        while CACurrentMediaTime() < end {
            if let reading { read(changed: reading) }
            spin(min(1, end - CACurrentMediaTime()))
        }
        let result = meter.finish()
        (meter.onFrame, meter.onTurn) = (nil, nil)
        XCTAssertGreaterThan(list.contentOffset.y, 0)
        shot("scroll " + name)
        if !stalls.isEmpty { say("stalls " + stalls.joined(separator: " ")) }
        say(String(format: "scroll %@: hitch=%.1f ms/s stalls>16ms=%d longest=%.0f ms busy=%.0f%% fps=%.0f", name,
                   result.hitch, result.stalls, result.longest, result.busy / seconds / 10, result.fps))
        return result
    }

    /// The time from the tap to the end of the turn that put the page in place, and everything
    /// the main thread did for it.
    private func open(_ name: String, _ entry: FeedEntry, reading: Bool) -> (shown: Double, result: Result) {
        let before = pages()
        var shown: Double?
        meter.reset()
        let start = CACurrentMediaTime()
        meter.onTurn = { [unowned self] in
            if shown == nil, self.pages() > before { shown = (CACurrentMediaTime() - start) * 1000 }
        }
        NotificationCenter.default.post(name: FeedMock.tap, object: entry)
        if reading { read(changed: true) }
        while shown == nil, CACurrentMediaTime() - start < 8 { spin(0.05) }
        spin(0.7)
        meter.onTurn = nil
        let result = meter.finish()
        shot(name)
        say(String(format: "tap %@: shown=%.0f ms longest=%.0f ms busy=%.0f ms", name, shown ?? -1, result.longest, result.busy))
        XCTAssertNotNil(shown, "\(name): no page opened")
        return (shown ?? .infinity, result)
    }

    @discardableResult private func back() -> Double {
        meter.reset()
        NotificationCenter.default.post(name: FeedMock.tap, object: nil)
        let start = CACurrentMediaTime()
        while pages() > 1, CACurrentMediaTime() - start < 8 { spin(0.05) }
        spin(0.7)
        return meter.finish().longest
    }

    private func type(_ name: String, into field: UIView & UIKeyInput, keys: Int = 40, reading: Bool) -> [Double] {
        var typed: [Double] = []
        for i in 0..<keys {
            if reading, i % 10 == 0 { read(changed: true) }
            meter.reset()
            field.insertText(i % 6 == 5 ? " " : "a")
            spin(0.05)
            typed.append(meter.finish().longest)
        }
        say(String(format: "key %@: median=%.1f p95=%.1f max=%.1f ms", name, median(typed), typed.sorted()[keys * 95 / 100], typed.max() ?? 0))
        return typed
    }

    // Not `async`: a main-actor test that spins the run loop holds back the app's own tasks.
    func testAFeedOfARealSizeStaysSmooth() throws {
        setenv("HERDR_SCREENSHOT_MOCK", "feed", 1)
        let env = ProcessInfo.processInfo.environment
        var fixture = try env["PERF_FEED_FILE"].map { try FeedFixture(file: $0) } ?? FeedFixture(cards: Int(env["PERF_CARDS"] ?? "") ?? 320)
        fixture.givePictures()
        readings = (0..<4).map { fixture.reading($0) }
        FeedMock.served = readings[0]
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: FeedView())
        window.makeKeyAndVisible()
        meter = Meter()
        defer {
            meter.stop()
            window.isHidden = true
            window.rootViewController = nil
            // The last reading ends first: one on its way would stand in for the next test's.
            spin(1)
            FeedMock.served = nil
            store.forgetMock()
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("feed-mock-cache.json"))
            unsetenv("HERDR_SCREENSHOT_MOCK")
        }
        spin(4)
        say("window \(window.bounds.size) cards=\(store.entries.count) threads=\(store.threads.count) bytes=\(readings[0].count)")
        XCTAssertGreaterThan(store.entries.count, 100)

        // `PERF_PHASES=tap,key` runs those alone, to profile one.
        let phases = env["PERF_PHASES"].map { Set($0.split(separator: ",").map(String.init)) } ?? ["read", "scroll", "tap", "key"]
        say("begin")
        if phases.contains("read") { measureReadings() }
        if phases.contains("scroll") { try measureScrolling() }
        if phases.contains("tap") { try measureOpening() }
        if phases.contains("key") { try measureTyping() }
        say("end")
    }

    /// "Show 50 older": a page more each time it is asked for, at the end of the read cards, in no
    /// count, and still there after the feed is read again.
    func testOlderCardsComeWhenAskedFor() throws {
        setenv("HERDR_SCREENSHOT_MOCK", "feed", 1)
        readings = (0..<2).map { FeedFixture(cards: 40).reading($0) }
        FeedMock.served = readings[0]
        var asked: [String?] = []
        FeedMock.older = { before in
            asked.append(before)
            let page = before == nil ? 0 : 1
            let cards: [[String: Any]] = (0..<(page == 0 ? 50 : 7)).map { n in
                let card = #"{"title":"Old \#(page)-\#(n)","date":"2026-0\#(5 - page)-01T00:00:\#(10 + n)Z","work":{"state":"moving"}}"#
                return ["source": "fleet", "id": "old-\(page)-\(n)", "state": "informational", "read": false, "card": card]
            }
            var answer: [String: Any] = ["cards": cards, "messages": [[String: Any]]()]
            if page == 0 { answer["before"] = "next" }
            return try! JSONSerialization.data(withJSONObject: answer)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: FeedView())
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            spin(1)
            (FeedMock.served, FeedMock.older) = (nil, nil)
            store.forgetMock()
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("feed-mock-cache.json"))
            unsetenv("HERDR_SCREENSHOT_MOCK")
        }
        spin(2)
        let first = store.entries.count, unread = store.visible.filter { !store.isRead($0) }.count
        let above = store.buckets.filter { $0.bucket != .settled }.map(\.threads.count)
        XCTAssertEqual(asked.count, 0, "older cards are read only when asked for")
        XCTAssertTrue(store.hasOlder)
        for (count, more) in [(50, true), (57, false)] {
            try glideToEnd()
            shot("older, before \(count)")
            Task { await store.loadOlder() }
            spin(1)
            shot("older, after \(count)")
            XCTAssertEqual(store.entries.count, first + count)
            XCTAssertEqual(store.hasOlder, more)
            XCTAssertEqual(store.visible.last?.cardID.hasPrefix("old-"), true, "at the end of the read cards")
            XCTAssertEqual(store.visible.filter { !store.isRead($0) }.count, unread)
            XCTAssertEqual(store.buckets.filter { $0.bucket != .settled }.map(\.threads.count), above)
        }
        XCTAssertEqual(asked, [nil, "next"])
        try glideToEnd()
        shot("older, all")
        FeedMock.served = readings[1]
        Task { await store.load() }
        spin(1)
        XCTAssertEqual(store.entries.count, first + 57, "another reading keeps them")
        // An older card is read as it is: opening it writes no mark.
        let old = try XCTUnwrap(store.visible.last)
        store.setRead([old], true)
        XCTAssertFalse(store.readIDs.contains(old.id))
        // A card leaves the listing: nothing is read by itself, the older ones are offered
        // again, and a tap reads them anew, as far as they went.
        var fewer = try XCTUnwrap(JSONSerialization.jsonObject(with: readings[1]) as? [String: Any])
        fewer["cards"] = Array(try XCTUnwrap(fewer["cards"] as? [Any]).dropLast())
        let listed = store.entries.count
        FeedMock.served = try JSONSerialization.data(withJSONObject: fewer)
        Task { await store.load() }
        spin(1)
        XCTAssertEqual(store.entries.count, listed - 1)
        XCTAssertEqual(asked.count, 2)
        XCTAssertTrue(store.hasOlder)
        Task { await store.loadOlder() }
        spin(1)
        XCTAssertEqual(asked, [nil, "next", nil, "next"])
        XCTAssertEqual(store.entries.count, listed - 1)
        XCTAssertFalse(store.hasOlder)
    }

    /// To the end of the list as a finger gets there: a lazy list knows its height only by passing.
    private func glideToEnd() throws {
        let list = try XCTUnwrap(views(UIScrollView.self, in: window).max { $0.contentSize.height < $1.contentSize.height })
        func end() -> CGFloat { max(0, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom) }
        while list.contentOffset.y < end() - 1 {
            list.contentOffset.y = min(list.contentOffset.y + 60, end())
            spin(0.016)
        }
        spin(0.5)
        say("end of the list: y=\(Int(list.contentOffset.y)) of \(Int(list.contentSize.height)), window \(Int(list.bounds.height))")
    }

    private func measureReadings() {
        meter.reset(); spin(2)
        let idle = meter.finish()
        say(String(format: "idle: hitch=%.1f ms/s fps=%.0f busy=%.0f ms", idle.hitch, idle.fps, idle.busy))
        for changed in [false, true] {
            var longest: [Double] = [], busy: [Double] = []
            for _ in 0..<6 {
                meter.reset(); read(changed: changed); spin(0.8)
                let result = meter.finish()
                longest.append(result.longest); busy.append(result.busy)
            }
            say(String(format: "reading %@: longest=%.0f ms busy=%.0f ms", changed ? "changed" : "unchanged", median(longest), median(busy)))
        }

    }

    private func measureScrolling() throws {
        _ = try scroll("first pass", reading: nil)
        let alone = try scroll("alone", reading: nil)
        _ = try scroll("while read, unchanged", reading: false)
        let read = try scroll("while read, changed", reading: true)
        XCTAssertLessThan(alone.hitch, 25, "the Feed drops frames as it scrolls")
        XCTAssertLessThan(read.hitch, 50, "the Feed drops frames as it scrolls while it is read")
    }

    private func steps(_ entry: FeedEntry) -> Int { store.thread(entry)?.steps.count ?? 0 }

    private func waiting() throws -> FeedEntry {
        try XCTUnwrap(store.threads.map(\.head).first { $0.isPending() && store.takesDiscussion($0) })
    }

    private func measureOpening() throws {
        let heads = store.threads.map(\.head)
        let waiting = try waiting()
        let digest = try XCTUnwrap(heads.max { $0.body.utf8.count < $1.body.utf8.count })
        let longest = try XCTUnwrap(heads.max { steps($0) < steps($1) })
        let short = try XCTUnwrap(heads.first { !$0.isPending() && steps($0) < 3 && $0.body.utf8.count < 4000 })
        var shown: [Double] = []
        for reading in [false, true] {
            for (name, entry) in [("short", short), ("waiting", waiting), ("history of \(steps(longest))", longest), ("body of \(digest.body.utf8.count / 1000) kB", digest)] {
                shown.append(open(name + (reading ? " while read" : ""), entry, reading: reading).shown)
                say(String(format: "back: longest=%.0f ms", back()))
            }
        }
        XCTAssertLessThan(median(shown), 250, "a card opens slowly")
    }

    private func measureTyping() throws {
        _ = open("waiting, to type", try waiting(), reading: false)
        let reply = try XCTUnwrap(views(UITextView.self, in: window).first { $0.isEditable }, "no reply field on screen")
        XCTAssertTrue(reply.becomeFirstResponder())
        spin(1)
        _ = type("reply", into: reply, reading: false)
        XCTAssertLessThan(median(type("reply while read", into: reply, reading: true)), 50, "typing a reply waits for the Feed")
        reply.resignFirstResponder()
        back()

        let search = try XCTUnwrap(views(UITextField.self, in: window).first, "no search field on screen")
        XCTAssertTrue(search.becomeFirstResponder())
        spin(1)
        XCTAssertLessThan(median(type("search", into: search, keys: 12, reading: false)), 50, "typing in the search field waits for the search")
        search.resignFirstResponder()
        spin(0.5)
    }
}

/// A `feed.list` answer of a busy machine's size and shape: about 4 MB for 320 cards, half of
/// them kept answers, most histories short and a few at herdr's limit of 100 steps, one digest
/// of 79 kB, pictures on some.
struct FeedFixture {
    private var listing: [String: Any]
    private var cards: [[String: Any]] { get { listing["cards"] as! [[String: Any]] } set { listing["cards"] = newValue } }

    init(file: String) throws {
        let whole = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file))) as! [String: Any]
        listing = whole["result"] as? [String: Any] ?? whole
    }

    private static func text(_ fields: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
    }

    init(cards count: Int) {
        let now = Date(), format = ISO8601DateFormatter()
        func at(_ minutes: Int) -> String { format.string(from: now.addingTimeInterval(-Double(minutes) * 60)) }
        func body(_ i: Int, bytes: Int) -> String {
            var text = "", part = 0
            while text.utf8.count < bytes {
                text += "### Part \(part)\n\nCard \(i) has **bold**, `code` and https://example.com/\(i)/\(part)，后面是中文说明，写得和真的一样长。\n\n- one item with `a/path.swift`\n- another item with more words in it, and **a number** 42\n\n"
                if part % 4 == 3 { text += "| Name | Before | After |\n|---|---|---|\n| scroll | 120 ms | 4 ms |\n| tap | 300 ms | 60 ms |\n\n" }
                part += 1
            }
            return text
        }
        let steps = [0, 0, 1, 2, 2, 3, 6, 20, 50, 75]
        let sizes = [800, 1500, 2000, 2400, 2600, 2900, 3400, 4200, 5000, 6500]
        var made: [[String: Any]] = [], messages: [[String: Any]] = []
        for i in 0..<count {
            // Every other card is the answer kept of the one before it.
            let kept = i % 2 == 1, own = i / 2, name = "card-\(own)", age = own * 25 + 10
            let history: [[String: Any]] = (0..<(own == 3 ? 100 : steps[(own * 7) % 10])).map { step in
                ["at": at(age + 20 * (100 - step)), "kind": ["progress", "merged", "note", "validated"][step % 4], "by": "worker-\(own % 9)",
                 "text": "Step \(step) of card \(own): what was done, what it was checked with, and 接下来要做的事情 in a sentence or two, as long as most are."]
            }
            var fields: [String: Any] = ["title": "Card \(own)：a title about as long as most of them are", "date": at(age + (kept ? 60 : 0)),
                                         "body": body(own, bytes: own == 5 && !kept ? 79_000 : sizes[(own * 3) % 10]), "history": history]
            var card: [String: Any] = ["source": ["fleet", "fleet", "fleet", "growth", "sre"][own % 5], "id": kept ? "\(name)/ans-1" : name,
                                       "read": own % 12 != 0, "history": history, "images": [[String: Any]](),
                                       "question": ["source": "fleet", "id": name, "generation": kept ? "g1" : "g2"], "revision": "r0"]
            let asks = kept || own % 10 == 0
            if asks { fields["actions"] = [["id": "ok", "label": "批准"], ["id": "no", "label": "不要", "role": "destructive"]] }
            if kept {
                card["state"] = "done"
                card["reply"] = Self.text(["action": "ok", "text": "好，就这样做", "at": at(age + 50)])
                card["receipt"] = ["status": "done", "text": "Done as asked; the result is on the card.", "by": "worker", "at": at(age + 40)]
            } else {
                card["state"] = asks ? "unanswered" : "informational"
                if !asks { fields["work"] = ["state": ["moving", "done", "done", "blocked", "done"][(own / 2) % 5], "priority": own, "progress": "step \(own)", "progress_at": at(age)] }
            }
            if own % 9 == 0 { card["images"] = (0..<3).map { ["sha256": "", "mime": "image/jpeg", "size": 1, "name": "picture-\($0).jpg"] } }
            card["card"] = Self.text(fields)
            made.append(card)
            if own % 5 == 0, !kept { messages.append(["source": card["source"]!, "id": name, "message": "m-\(own)", "at": at(age + 5), "text": "What about this one?"]) }
        }
        listing = ["cards": made, "messages": messages, "orders": [], "requests": []]
    }

    /// The cards' pictures become photos made here and kept in the app's cache, so they load and
    /// decode as real ones do without a machine to ask.
    @MainActor mutating func givePictures() {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photos: [[String: Any]] = (0..<8).map { n in
            let data = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1600), format: format).jpegData(withCompressionQuality: 0.8) { context in
                for x in 0..<60 { for y in 0..<40 {
                    UIColor(hue: CGFloat((x * 7 + y * 13 + n * 31) % 100) / 100, saturation: 0.6, brightness: 0.8, alpha: 1).setFill()
                    context.fill(CGRect(x: x * 40, y: y * 40, width: 40, height: 40))
                } }
            }
            let sha = AgentAvatarImage.sha256(of: data)
            FeedImageLoader.cache.store(data, sha256: sha)
            return ["sha256": sha, "mime": "image/jpeg", "size": data.count, "name": "photo-\(n).jpg"]
        }
        var next = 0
        cards = cards.map { card in
            var card = card
            card["images"] = (card["images"] as? [Any] ?? []).prefix(4).map { _ in next += 1; return photos[next % photos.count] }
            return card
        }
    }

    /// The feed at its `n`th reading: after the first, one card has another step.
    func reading(_ n: Int) -> Data {
        var copy = self
        if n > 0, let index = cards.indices.filter({ cards[$0]["state"] as? String == "informational" }).dropFirst(n).first {
            var card = cards[index]
            let step: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(Double(n))), "kind": "progress", "text": "Reading \(n)", "by": "worker"]
            card["history"] = Array((card["history"] as? [[String: Any]] ?? []).suffix(99)) + [step]
            card["revision"] = "r\(n)"
            copy.cards[index] = card
        }
        return try! JSONSerialization.data(withJSONObject: copy.listing)
    }
}
