import Foundation
import XCTest
@testable import HerdrKit

final class VoiceMicCaptureGateTests: XCTestCase {
    private var gate = MicCaptureGate()

    private func frames(_ start: Double?, count: Int = 8, rate: Double = 8) -> Range<Int>? {
        gate.allowedFrames(start: start, count: count, sampleRate: rate)
    }

    func testInitialAttachAndLateDelivery() {
        XCTAssertNil(frames(3))
        gate.setAttached(true, at: 4)
        XCTAssertNil(frames(3))
        XCTAssertNil(frames(3.01)) // final sample is still before the cutoff
        XCTAssertEqual(frames(3.125), 7..<8)
        XCTAssertEqual(frames(4), 0..<8)
        XCTAssertNil(frames(2)) // late even after a complete, good callback
        XCTAssertEqual(frames(5), 0..<8)
    }

    func testStraddlingMuteDropsEntireBufferAndUnmuteTrimsFractionalSample() {
        gate.setAttached(true, at: 1)
        let first = gate.generation
        gate.setMuted(true, at: 2.5)
        XCTAssertNil(frames(2))
        XCTAssertNil(frames(3))
        XCTAssertNil(gate.generation)
        gate.setMuted(false, at: 4.51)
        XCTAssertNotEqual(first, gate.generation)
        XCTAssertEqual(frames(4), 5..<8)
        XCTAssertEqual(frames(4.51), 0..<8)
    }

    func testReattachmentAndTapReplacementEachCutOffEarlierSamples() {
        gate.setAttached(true, at: 1)
        let first = gate.generation
        gate.setAttached(false, at: 2)
        XCTAssertNil(frames(1.5))
        gate.setAttached(true, at: 3.25)
        XCTAssertNotEqual(first, gate.generation)
        XCTAssertEqual(frames(3), 2..<8)
        let second = gate.generation
        gate.replaceInput(at: 3.75)
        XCTAssertNotEqual(second, gate.generation)
        XCTAssertEqual(frames(3), 6..<8)
    }

    func testBackToBackTransitionsAllowOnlyLastOpenInterval() {
        gate.setAttached(true, at: 1)
        gate.setMuted(true, at: 2.125)
        gate.setAttached(false, at: 2.25)
        gate.setMuted(false, at: 2.375)
        XCTAssertNil(gate.generation)
        gate.setMuted(true, at: 2.5)
        gate.setAttached(true, at: 2.625)
        gate.replaceInput(at: 2.75)
        XCTAssertNil(gate.generation)
        gate.setMuted(false, at: 2.875)
        XCTAssertEqual(frames(2), 7..<8)
        gate.setMuted(true, at: 3)
        gate.setMuted(false, at: 3)
        gate.replaceInput(at: 2.5) // a clock regression must never relax the gate
        XCTAssertNil(frames(2))
        XCTAssertEqual(frames(3), 0..<8)
    }

    func testMissingTimeDropsBoundaryCallbackEvenWhenFinalStateIsUnchanged() {
        gate.setAttached(true, at: 1)
        XCTAssertNil(frames(nil))
        XCTAssertEqual(frames(nil), 0..<8)
        gate.setAttached(true, at: 2)
        gate.setMuted(false, at: 2)
        XCTAssertEqual(frames(nil), 0..<8)
        gate.setMuted(true, at: 3)
        XCTAssertNil(frames(nil))
        gate.setMuted(false, at: 4)
        XCTAssertNil(frames(nil))
        XCTAssertEqual(frames(nil), 0..<8)
        gate.setAttached(false, at: 5)
        gate.setAttached(true, at: 6)
        XCTAssertNil(frames(nil))
        gate.replaceInput(at: 7)
        XCTAssertNil(frames(nil))
        XCTAssertEqual(frames(6.75), 2..<8)
        XCTAssertEqual(frames(nil), 0..<8)
    }

    func testPreTransitionCallbacksDoNotConsumeTheMissingTimeSafeguard() {
        gate.setAttached(true, at: 1)
        gate.setMuted(true, at: 2)
        gate.setMuted(false, at: 5)
        XCTAssertNil(frames(3))
        XCTAssertNil(frames(4))
        XCTAssertNil(frames(.nan))
        XCTAssertNil(frames(nil))
        XCTAssertEqual(frames(nil), 0..<8)
        XCTAssertEqual(frames(4.75), 2..<8)
    }

    func testInvalidLengthsRatesAndTimesFailClosed() {
        gate.setAttached(true, at: 1)
        for invalid in [Double.nan, .infinity, -.infinity, -1] {
            XCTAssertNil(frames(invalid))
            XCTAssertNil(frames(2, rate: invalid))
        }
        XCTAssertNil(frames(2, rate: 0))
        XCTAssertNil(frames(2, count: 0))
        XCTAssertNil(frames(2, count: -1))
        XCTAssertNil(frames(0, rate: .greatestFiniteMagnitude))
    }

    func testAllSampleBoundariesAtHardwareRates() throws {
        for rate in [16_000, 44_100, 48_000] {
            let count = rate / 50
            for boundary in 0..<count {
                // Transition a quarter sample before each frame (except the first).
                let start = 123_456.0
                let cutoff = start + max(0, Double(boundary) - 0.25) / Double(rate)
                gate.setAttached(true, at: start)
                gate.setMuted(true, at: cutoff)
                gate.setMuted(false, at: cutoff)
                XCTAssertEqual(frames(start, count: count, rate: Double(rate)), boundary..<count)
                gate = MicCaptureGate()
            }
        }
    }

    func testRetiredTapCannotConsumeNewInputsBoundaryOrSupplySamples() throws {
        let mic = VoiceCallMicrophone()
        mic.setChannelReady(true)
        let old = mic.resetInput()
        let input = mic.resetInput()
        XCTAssertNil(mic.capture(inputID: old, start: nil, count: 10, sampleRate: 10))
        XCTAssertNil(mic.capture(inputID: input, start: nil, count: 10, sampleRate: 10))
        XCTAssertNil(mic.capture(inputID: old, start: nil, count: 10, sampleRate: 10))
        let capture = try XCTUnwrap(mic.capture(inputID: input, start: nil, count: 10, sampleRate: 10))
        XCTAssertEqual(capture.frames, 0..<10)
        mic.resetInput()
        XCTAssertTrue(mic.append(Data(count: 640), generation: capture.generation).isEmpty)
    }
}
