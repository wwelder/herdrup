import Citadel
import Foundation
import NIOCore
import XCTest
@testable import HerdrKit

final class VoiceCallChannelTests: XCTestCase {
    private struct Link: RequestChannelLink {
        typealias Output = @Sendable (ExecCommandOutput) async -> Void
        let script: @Sendable (AsyncStream<ByteBuffer>, @escaping Output) async throws -> Void
        func run(stdin: AsyncStream<ByteBuffer>, onOutput: @escaping Output) async throws {
            try await script(stdin, onOutput)
        }
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() -> Int { lock.withLock { count += 1; return count } }
    }

    private static func state(_ phase: String, muted: Bool = false) throws -> Data {
        let json = #"{"v":1,"call_id":"id","state":"\#(phase)","muted":\#(muted),"reason":"hangup"}"#
        return try VoiceCallFrame(kind: .state, payload: Data(json.utf8)).encoded()
    }

    private let fast = VoiceCallChannel.Timings(channelOpen: .milliseconds(250),
                                                ping: .milliseconds(15), silence: .seconds(1),
                                                initialRetry: .milliseconds(5), maximumRetry: .milliseconds(20),
                                                grace: .seconds(2))

    @MainActor func testDuplexPingControlsAndEnd() async {
        let (resume, writer) = AsyncStream<Void>.makeStream()
        let link = Link { stdin, output in
            var decoder = VoiceCallFrame.Decoder()
            var controls: [String] = []
            var mics: [Data] = []
            for await buffer in stdin {
                for frame in try decoder.append(Data(buffer.readableBytesView)) {
                    if frame.kind == .mic { mics.append(frame.payload); continue }
                    XCTAssertEqual(frame.kind, .control)
                    let object = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
                    let op = try XCTUnwrap(object?["op"] as? String)
                    if op != "ping" { controls.append(op) }
                    switch op {
                    case "hello":
                        XCTAssertEqual(object?["client"] as? String, "herdrup/2")
                        let state = try Self.state("listening")
                        await output(.stdout(ByteBuffer(bytes: state.prefix(3))))
                        await output(.stdout(ByteBuffer(bytes: state.dropFirst(3))))
                        // Stall even the SSH stdin reader across mute and unmute.
                        for await _ in resume {}
                    case "ping":
                        XCTAssertNotNil(object?["t"] as? NSNumber)
                        let audio = try VoiceCallFrame(kind: .audio, payload: Data([3, 4]))
                        await output(.stdout(ByteBuffer(bytes: audio.encoded())))
                    case "hangup":
                        // The rapid pair may coalesce before the actor runs.
                        XCTAssertEqual(controls.prefix(2), ["hello", "unmute"])
                        XCTAssertEqual(controls.suffix(2), ["unmute", "hangup"])
                        XCTAssertEqual(mics, [Data(repeating: 5, count: 640)])
                        await output(.stdout(ByteBuffer(bytes: try Self.state("ended"))))
                        return
                    default: break
                    }
                }
            }
        }
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: fast, openLink: { _ in link },
                                       stop: { XCTFail("Hangup was acknowledged") })
        let source = Source()
        source.bind(to: channel.microphone)
        await channel.start()
        var gotAudio = false, ended = false
        for await event in channel.events {
            switch event {
            case .state(let state):
                XCTAssertEqual(state.state, .listening)
                let mic = channel.microphone
                await source.waitForCapture(mic)
                guard let first = mic.captureGeneration else { return XCTFail("Missing capture") }
                let queued = mic.append(Data(repeating: 1, count: 1282), generation: first)
                XCTAssertEqual(queued.count, 2)
                await channel.send(mic: queued[0])
                channel.mute()
                XCTAssertNil(mic.captureGeneration)
                XCTAssertTrue(mic.append(Data(count: 640), generation: first).isEmpty)
                channel.unmute()
                guard let second = mic.captureGeneration else { return XCTFail("Missing capture") }
                XCTAssertNotEqual(first, second)
                await channel.send(mic: queued[1]) // a stalled writer resumes
                XCTAssertTrue(mic.append(Data(count: 640), generation: first).isEmpty)
                XCTAssertTrue(mic.append(Data(repeating: 5, count: 638), generation: second).isEmpty)
                for chunk in mic.append(Data([5, 5]), generation: second) { await channel.send(mic: chunk) }
                writer.finish()
            case .audio(let data):
                XCTAssertEqual(data, Data([3, 4]))
                gotAudio = true
                await channel.hangup()
            case .ended(let reason):
                XCTAssertEqual(reason, "hangup")
                ended = true
            }
        }
        XCTAssertTrue(gotAudio && ended)
        XCTAssertNil(channel.microphone.captureGeneration)
    }

    @MainActor func testFuturePhaseIsLiveAndReconnectingStillDropsTheLink() async {
        let (resume, gate) = AsyncStream<Void>.makeStream()
        let attempts = Recorder()
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: fast, openLink: { path in
            let attempt = attempts.increment()
            return Link { _, output in
                if attempt == 1 {
                    XCTAssertEqual(path, .shared)
                    await output(.stdout(ByteBuffer(bytes: try Self.state("future"))))
                    for await _ in resume {}
                    await output(.stdout(ByteBuffer(bytes: try Self.state("reconnecting"))))
                } else {
                    XCTAssertEqual(path, .dedicated)
                    await output(.stdout(ByteBuffer(bytes: try Self.state("ended"))))
                }
            }
        }, stop: { XCTFail("Unexpected stop") })
        let source = Source()
        source.bind(to: channel.microphone)
        await channel.start()
        var phases: [VoiceCallPhase] = []
        for await event in channel.events {
            guard case .state(let state) = event else { continue }
            phases.append(state.state)
            if state.state == .unknown {
                await source.waitForCapture(channel.microphone)
                XCTAssertNotNil(channel.microphone.captureGeneration)
            } else {
                XCTAssertNil(channel.microphone.captureGeneration)
            }
            gate.finish()
        }
        XCTAssertEqual(phases, [.unknown, .reconnecting])
        XCTAssertEqual(attempts.value, 2)
    }

    @MainActor func testReattachRejectsOldFramesAndPartialSamples() async throws {
        let attempts = Recorder()
        let (drop, gate) = AsyncStream<Void>.makeStream()
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: fast, openLink: { _ in
            let attempt = attempts.increment()
            return Link { stdin, output in
                await output(.stdout(ByteBuffer(bytes: try Self.state("listening"))))
                if attempt == 1 {
                    for await _ in drop {}
                    return
                }
                var decoder = VoiceCallFrame.Decoder()
                for await bytes in stdin {
                    for frame in try decoder.append(Data(bytes.readableBytesView)) where frame.kind == .mic {
                        XCTAssertEqual(frame.payload, Data(repeating: 3, count: 640))
                        await output(.stdout(ByteBuffer(bytes: try Self.state("ended"))))
                        return
                    }
                }
            }
        }, stop: { XCTFail("Host ended the call") })
        let mic = channel.microphone
        XCTAssertNil(mic.captureGeneration)
        let source = Source()
        source.bind(to: channel.microphone)
        await channel.start()
        var queued: VoiceCallMicrophone.Chunk?
        var last: String?
        for await event in channel.events {
            if case .ended(let reason) = event { last = reason }
            guard case .state(let state) = event, state.state == .listening else { continue }
            await source.waitForCapture(mic)
            let generation = try XCTUnwrap(mic.captureGeneration)
            if let queued {
                await channel.send(mic: queued)
                let frames = mic.append(Data(repeating: 3, count: 640), generation: generation)
                await channel.send(mic: try XCTUnwrap(frames.first))
            } else {
                queued = try XCTUnwrap(mic.append(Data(repeating: 1, count: 700), generation: generation).first)
                gate.finish()
            }
        }
        XCTAssertEqual(last, "hangup")
    }

    func testSourcePolicyOnlyOpensOneOfSixteenCombinations() {
        for bits in 0..<16 {
            let policy = VoiceCaptureSourcePolicy(attached: bits & 1 != 0, userMuted: bits & 2 != 0,
                                                  interruptionHold: bits & 4 != 0, callActive: bits & 8 != 0)
            XCTAssertEqual(policy.sourceMuted, bits != 9, "policy: \(policy)")
        }
    }

    @MainActor private final class Source {
        var writes: [Bool] = []
        var muted: Bool? { writes.last }
        var events: [String] = []
        var installed = Set<UUID>()
        var tap: ((Data) -> [VoiceCallMicrophone.Chunk])?
        var onInstall: (() -> Void)?

        func bind(to mic: VoiceCallMicrophone) {
            mic.bindSource(mute: { [self, weak mic] muted in
                MainActor.preconditionIsolated()
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertNil(mic?.captureGeneration)
                if !muted { XCTAssertNotNil(tap) }
                events.append(muted ? "mute" : "unmute")
                writes.append(muted)
            }, removeTap: { [self] in
                MainActor.preconditionIsolated()
                XCTAssertEqual(muted, true)
                XCTAssertNotNil(tap)
                events.append("remove")
                tap = nil
            }, installTap: { [self, weak mic] id in
                MainActor.preconditionIsolated()
                XCTAssertEqual(muted, true)
                XCTAssertNil(tap)
                XCTAssertTrue(installed.insert(id).inserted)
                events.append("install")
                tap = { [weak mic] data in
                    guard let mic, mic.isCapturing(tapID: id) else { return [] }
                    return mic.append(data, generation: id)
                }
                onInstall?()
                return true
            })
        }

        func waitForCapture(_ mic: VoiceCallMicrophone) async {
            let deadline = ContinuousClock.now + .seconds(1)
            while mic.captureGeneration == nil && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertNotNil(mic.captureGeneration)
            XCTAssertEqual(muted, false)
        }

        func waitForWrites(_ count: Int) async {
            let deadline = ContinuousClock.now + .seconds(1)
            while writes.count < count && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertEqual(writes.count, count)
        }
    }

    @MainActor func testSourceFollowsHoldRebuildAndPermanentEnd() async throws {
        let channel = VoiceCallChannel(callID: "id", version: "2",
            openLink: { _ in throw TransportError.closedBeforeResponse }, stop: {})
        let mic = channel.microphone
        let first = Source()
        first.bind(to: mic)
        XCTAssertEqual(first.muted, true)
        mic.setChannelReady(true)
        await first.waitForWrites(3)
        XCTAssertEqual(first.muted, false)
        let before = try XCTUnwrap(mic.captureGeneration)
        channel.setInterruptionHold(true)
        XCTAssertEqual(first.muted, true)
        channel.mute()
        channel.setInterruptionHold(false)
        XCTAssertEqual(first.muted, true)
        channel.unmute()
        XCTAssertEqual(first.muted, false)
        XCTAssertNotEqual(mic.captureGeneration, before)
        // Queue a close but retire the graph before the main actor can run it.
        mic.setChannelReady(false)
        XCTAssertNil(mic.captureGeneration)
        mic.resetInput()
        XCTAssertEqual(first.writes, [true, true, false, true, true, false, true])
        let replacement = Source()
        mic.setChannelReady(true) // S while the replacement is starting
        XCTAssertTrue(replacement.writes.isEmpty)
        replacement.bind(to: mic)
        XCTAssertEqual(replacement.writes, [true, false])
        mic.endCapture()
        mic.setChannelReady(false)
        mic.setChannelReady(true)
        channel.unmute()
        XCTAssertNil(mic.captureGeneration)
        await replacement.waitForWrites(3)
        XCTAssertEqual(replacement.writes, [true, false, true])
        XCTAssertEqual(first.writes, [true, true, false, true, true, false, true])
    }

    @MainActor func testSourceClosesOnLossBeforeAConsumerDrainsEvents() async {
        let source = Source()
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: fast, openLink: { path in
            await source.waitForWrites(path == .shared ? 1 : 4)
            return Link { _, output in
                await output(.stdout(ByteBuffer(bytes: try Self.state("listening"))))
                await source.waitForWrites(path == .shared ? 3 : 6)
                if path == .dedicated {
                    await output(.stdout(ByteBuffer(bytes: try Self.state("ended"))))
                    await source.waitForWrites(7)
                }
            }
        }, stop: { XCTFail("Unexpected stop") })
        source.bind(to: channel.microphone)
        await channel.start()
        var last: VoiceCallChannel.Event?
        for await event in channel.events { last = event }
        XCTAssertEqual(last, .ended("hangup"))
        XCTAssertEqual(source.writes, [true, true, false, true, true, false, true])
    }

    @MainActor func testLocalMuteClosesCaptureBeforeChannelProcessesControl() async throws {
        let mic = VoiceCallMicrophone()
        mic.setChannelReady(true)
        let source = Source()
        source.bind(to: mic)
        let initial = try XCTUnwrap(mic.captureGeneration)
        XCTAssertTrue(mic.append(Data(count: 638), generation: initial).isEmpty)
        mic.setMuted(true)
        mic.setChannelReady(true) // in-flight state event
        XCTAssertNil(mic.captureGeneration)
        mic.setChannelReady(false)
        mic.setMuted(false)
        XCTAssertNil(mic.captureGeneration)
        mic.setChannelReady(true)
        await source.waitForCapture(mic)
        let next = try XCTUnwrap(mic.captureGeneration)
        XCTAssertNotEqual(initial, next)
        XCTAssertTrue(mic.append(Data(count: 2), generation: next).isEmpty)
    }

    @MainActor func testChannelReleaseClosesARetainedTap() throws {
        var channel: VoiceCallChannel? = VoiceCallChannel(callID: "id", version: "2",
            openLink: { _ in Link { _, _ in XCTFail("Unexpected attachment") } }, stop: {})
        let mic = try XCTUnwrap(channel?.microphone)
        mic.setChannelReady(true)
        Source().bind(to: mic)
        let live = try XCTUnwrap(mic.captureGeneration)
        channel = nil
        XCTAssertNil(mic.captureGeneration)
        XCTAssertTrue(mic.append(Data(count: 640), generation: live).isEmpty)
    }

    @MainActor func testLossAndReattachWhileMainActorBusyDropDelayedDetachedAudio() async throws {
        let mic = VoiceCallMicrophone()
        let source = Source()
        mic.setChannelReady(true)
        XCTAssertNil(mic.captureGeneration)
        source.bind(to: mic)
        let old = try XCTUnwrap(source.tap)
        let speech = Data(repeating: 1, count: 640)
        XCTAssertEqual(old(speech).count, 1)

        // No suspension on main until both transitions have happened.
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            mic.setChannelReady(false)
            XCTAssertNil(mic.captureGeneration)
            mic.setChannelReady(true)
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(source.muted, false) // physical close still queued
        let detached = try XCTUnwrap(source.tap)
        XCTAssertNil(mic.captureGeneration)
        XCTAssertTrue(detached(speech).isEmpty)
        await source.waitForCapture(mic)
        XCTAssertEqual(source.events, ["mute", "install", "unmute", "mute", "remove", "install", "unmute"])
        XCTAssertTrue(old(speech).isEmpty)
        XCTAssertTrue(detached(speech).isEmpty)
        XCTAssertEqual(source.tap?(speech).count, 1)
    }

    @MainActor func testEveryUnmuteAndReleaseOfHoldRequiresAFreshTap() async throws {
        let mic = VoiceCallMicrophone()
        mic.setChannelReady(true)
        let source = Source()
        source.bind(to: mic)
        let speech = Data(repeating: 2, count: 640)
        for hold in [false, false, true, false, true] {
            let before = try XCTUnwrap(source.tap)
            XCTAssertTrue(before(Data(count: 638)).isEmpty)
            if hold { mic.setHold(true) } else { mic.setMuted(true) }
            XCTAssertNil(mic.captureGeneration)
            let closed = try XCTUnwrap(source.tap)
            if hold { mic.setHold(false) } else { mic.setMuted(false) }
            XCTAssertEqual(source.events.suffix(5), ["mute", "mute", "remove", "install", "unmute"])
            XCTAssertTrue(before(speech).isEmpty)
            XCTAssertTrue(closed(speech).isEmpty)
            XCTAssertEqual(source.tap?(speech).first?.bytes, speech)
        }
        XCTAssertEqual(source.installed.count, 6)
    }

    @MainActor func testSynchronousHoldDuringInstallationCannotUnmute() async throws {
        let mic = VoiceCallMicrophone()
        mic.setChannelReady(true)
        let source = Source()
        source.onInstall = { [weak source] in
            source?.onInstall = nil
            mic.setHold(true)
        }
        source.bind(to: mic)
        XCTAssertTrue(mic.interruptionHold)
        XCTAssertEqual(source.writes, [true, true])
        XCTAssertNil(mic.captureGeneration)
        let obsolete = try XCTUnwrap(source.tap)
        mic.setHold(false)
        XCTAssertTrue(obsolete(Data(count: 640)).isEmpty)
        XCTAssertEqual(source.tap?(Data(count: 640)).count, 1)
    }

    @MainActor func testLossDuringInstallCannotCommitAnObsoleteOpen() async throws {
        let mic = VoiceCallMicrophone()
        mic.setChannelReady(true)
        let source = Source()
        source.onInstall = { [weak source] in
            source?.onInstall = nil
            mic.setChannelReady(false)
            mic.setChannelReady(true)
        }
        source.bind(to: mic)
        let obsolete = try XCTUnwrap(source.tap)
        XCTAssertNil(mic.captureGeneration)
        XCTAssertEqual(source.muted, true)
        await source.waitForCapture(mic)
        XCTAssertTrue(obsolete(Data(count: 640)).isEmpty)
        XCTAssertEqual(source.events, ["mute", "install", "mute", "remove", "install", "unmute"])
    }

    @MainActor func testReplacingInputInvalidatesItsTailWithoutReopeningAMutedMic() async throws {
        let mic = VoiceCallMicrophone()
        mic.setChannelReady(true)
        let first = Source()
        first.bind(to: mic)
        let old = try XCTUnwrap(first.tap)
        XCTAssertTrue(old(Data(count: 638)).isEmpty)
        mic.resetInput()
        XCTAssertNil(mic.captureGeneration)
        XCTAssertNil(first.tap)
        let replacement = Source()
        replacement.bind(to: mic)
        let fresh = try XCTUnwrap(replacement.tap)
        XCTAssertTrue(old(Data(count: 640)).isEmpty)
        XCTAssertTrue(fresh(Data(count: 2)).isEmpty)
        mic.setMuted(true)
        let mutedInput = Source()
        mutedInput.bind(to: mic)
        XCTAssertTrue(mic.localMuteIntent)
        XCTAssertNil(mic.captureGeneration)
        XCTAssertNil(mutedInput.tap)
        mic.setMuted(false)
        XCTAssertTrue(fresh(Data(count: 640)).isEmpty)
        XCTAssertEqual(mutedInput.tap?(Data(count: 640)).count, 1)
    }

    func testVoiceSetupAndHostGraceBudgets() {
        let timings = VoiceCallChannel.Timings()
        let handshake = Duration.nanoseconds(Int64(CitadelTransport.defaultConnectTimeoutNanoseconds))
        XCTAssertEqual(timings.channelOpen, .seconds(3))
        XCTAssertEqual(handshake, .seconds(15))
        XCTAssertEqual(timings.grace, .seconds(30))
        XCTAssertEqual(timings.healthyAfter, .seconds(5))
        XCTAssertLessThan(timings.channelOpen * 2 + timings.silence + timings.ping + handshake, timings.grace)
    }

    func testSharedFailureAndHeartbeatLossGiveDedicatedHandshakeItsOwnBudget() async {
        // Scale by 1/20. A 14 s handshake plus 2 s for the exec exceeds the
        // old combined limit. Backoff before the first fresh open would fail.
        let clock = VoiceCallChannel.Timings(channelOpen: .milliseconds(150),
                                            ping: .milliseconds(50), silence: .milliseconds(300),
                                            initialRetry: .seconds(2), grace: .milliseconds(1500))
        enum Failure: CaseIterable { case full, refused, stalledOpen, heartbeat }
        for failure in Failure.allCases {
            let shared = Recorder()
            let fresh = Recorder()
            let channel = VoiceCallChannel(callID: "id", version: "2", timings: clock, openLink: { path in
                switch path {
                case .shared:
                    XCTAssertEqual(shared.increment(), 1, "Reused the half-open shared connection")
                    if failure == .full { throw TransportError.closedBeforeResponse }
                    return Link { stdin, output in
                        if failure == .refused { throw TransportError.closedBeforeResponse }
                        if failure == .heartbeat {
                            await output(.stdout(ByteBuffer(bytes: try Self.state("listening"))))
                        }
                        for await _ in stdin {} // no more output, no EOF
                    }
                case .dedicated:
                    XCTAssertEqual(fresh.increment(), 1)
                    try await Task.sleep(for: .milliseconds(700))
                    return Link { _, output in
                        try await Task.sleep(for: .milliseconds(100))
                        let bytes = try Self.state("speaking") + Self.state("ended")
                        await output(.stdout(ByteBuffer(bytes: bytes)))
                    }
                }
            }, stop: { XCTFail("Recovery ran out of grace") })
            await channel.start()
            var phases: [VoiceCallPhase] = []
            var last: String?
            for await event in channel.events {
                if case .state(let state) = event { phases.append(state.state) }
                if case .ended(let reason) = event { last = reason }
            }
            XCTAssertEqual(phases, failure == .heartbeat ? [.listening, .reconnecting, .speaking] : [.reconnecting, .speaking])
            XCTAssertEqual(last, "hangup")
        }
    }

    func testStalledDedicatedExecDoesNotSpendTheNextHandshakeBudget() async {
        // A fast handshake followed by a silent exec should cost only the
        // channel-open timeout. The next slow handshake must still fit.
        var timings = fast
        timings.channelOpen = .milliseconds(100)
        timings.grace = .milliseconds(1000)
        let attempts = Recorder()
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: timings, openLink: { path in
            let attempt = attempts.increment()
            XCTAssertEqual(path, attempt == 1 ? .shared : .dedicated)
            if attempt == 1 { throw TransportError.closedBeforeResponse }
            if attempt == 2 { return Link { stdin, _ in for await _ in stdin {} } }
            XCTAssertEqual(attempt, 3)
            try await Task.sleep(for: .milliseconds(650))
            return Link { _, output in
                await output(.stdout(ByteBuffer(bytes: try Self.state("listening") + Self.state("ended"))))
            }
        }, stop: { XCTFail("Ran out of grace") })
        await channel.start()
        var phases: [VoiceCallPhase] = []
        for await event in channel.events {
            if case .state(let state) = event { phases.append(state.state) }
            if case .ended(let reason) = event { XCTAssertEqual(reason, "hangup") }
        }
        XCTAssertEqual(phases, [.reconnecting, .reconnecting, .listening])
    }

    func testFreshAttachAfterEOFAndFailedOpen() async {
        let count = Recorder()
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: fast, openLink: { path in
            let attempt = count.increment()
            XCTAssertEqual(path, attempt == 1 ? .shared : .dedicated)
            return Link { stdin, output in
                var iterator = stdin.makeAsyncIterator()
                let first = await iterator.next()
                XCTAssertNotNil(first)
                if attempt == 2 { throw TransportError.closedBeforeResponse }
                let bytes = try Self.state(attempt == 1 ? "thinking" : "speaking")
                await output(.stdout(ByteBuffer(bytes: bytes)))
                if attempt > 1 {
                    await output(.stdout(ByteBuffer(bytes: try Self.state("ended"))))
                }
            }
        }, stop: {})
        await channel.start()
        var phases: [VoiceCallPhase] = []
        var last: String?
        for await event in channel.events {
            if case .state(let state) = event { phases.append(state.state) }
            if case .ended(let reason) = event { last = reason }
        }
        XCTAssertEqual(phases.first, .thinking)
        XCTAssertTrue(phases.contains(.reconnecting))
        XCTAssertEqual(phases.last, .speaking)
        XCTAssertEqual(last, "hangup")
    }

    func testFinalAudioAndEndInOneReadStayOrdered() async throws {
        let pcm = Data([1, 2, 3, 4])
        let bytes = try VoiceCallFrame(kind: .audio, payload: pcm).encoded() + Self.state("ended")
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: fast, openLink: { _ in
            Link { _, output in await output(.stdout(ByteBuffer(bytes: bytes))) }
        }, stop: { XCTFail("Host confirmed termination") })
        await channel.start()
        var events: [VoiceCallChannel.Event] = []
        for await event in channel.events { events.append(event) }
        XCTAssertEqual(events, [.audio(pcm), .ended("hangup")])
        XCTAssertNil(channel.microphone.captureGeneration)
    }

    func testSlowOpenDoesNotConsumeLiveHeartbeat() async {
        var timings = fast
        timings.silence = .milliseconds(45)
        timings.channelOpen = .milliseconds(500)
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: timings, openLink: { _ in
            Link { _, output in
                try await Task.sleep(for: .milliseconds(120))
                let bytes = try Self.state("listening") + Self.state("ended")
                await output(.stdout(ByteBuffer(bytes: bytes)))
            }
        }, stop: { XCTFail("Host ended the call") })
        await channel.start()
        var phases: [VoiceCallPhase] = []
        for await event in channel.events {
            if case .state(let state) = event { phases.append(state.state) }
        }
        XCTAssertEqual(phases, [.listening])
    }

    func testFirstByteStartsSilenceTimeoutBeforeCompleteState() async {
        var timings = fast
        timings.silence = .milliseconds(45)
        timings.grace = .milliseconds(600)
        let count = Recorder()
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: timings, openLink: { _ in
            let attempt = count.increment()
            return Link { stdin, output in
                if attempt == 1 {
                    await output(.stdout(ByteBuffer(bytes: [0x53])))
                    for await _ in stdin {}
                } else {
                    await output(.stdout(ByteBuffer(bytes: try Self.state("ended"))))
                }
            }
        }, stop: { XCTFail("Host ended the call") })
        await channel.start()
        var last: String?
        for await event in channel.events {
            if case .ended(let reason) = event { last = reason }
        }
        XCTAssertEqual(last, "hangup")
    }

    func testDeadlineIncludesSilentLinksAndBackoff() async {
        var timings = fast
        timings.grace = .milliseconds(180)
        timings.channelOpen = .milliseconds(30)
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: timings, openLink: { _ in
            Link { stdin, _ in for await _ in stdin {} }
        }, stop: {})
        await channel.start()
        var endings: [String?] = []
        var reconnecting = false
        for await event in channel.events {
            if case .state(let state) = event { reconnecting = state.state == .reconnecting }
            if case .ended(let reason) = event { endings.append(reason) }
        }
        XCTAssertTrue(reconnecting)
        XCTAssertEqual(endings, ["connection_lost"])
    }

    func testFlappingAttachmentsSpendOneGraceEvenWhenLastLinkIsAttached() async {
        // Scale 30 s to 300 ms. Send one S per connection, including the
        // last one, which hangs without sending another S or EOF.
        var timings = fast
        timings.grace = .milliseconds(300)
        timings.healthyAfter = .milliseconds(50)
        timings.initialRetry = .milliseconds(40)
        timings.maximumRetry = .milliseconds(80)
        let attempts = Recorder()
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: timings, openLink: { _ in
            let attempt = attempts.increment()
            return Link { stdin, output in
                await output(.stdout(ByteBuffer(bytes: try Self.state("listening"))))
                if attempt == 5 { for await _ in stdin {} }
                if attempt > 5 { await output(.stdout(ByteBuffer(bytes: try Self.state("ended")))) }
            }
        }, stop: {})
        let start = ContinuousClock.now
        await channel.start()
        var arrivals: [ContinuousClock.Instant] = []
        var last: String?
        for await event in channel.events {
            if case .state(let state) = event, state.state == .listening { arrivals.append(.now) }
            if case .ended(let reason) = event { last = reason }
        }
        XCTAssertEqual(last, "connection_lost")
        XCTAssertNil(channel.microphone.captureGeneration)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(300))
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(800))
        XCTAssertEqual(arrivals.count, 5)
        for (index, pair) in zip(arrivals, arrivals.dropFirst()).enumerated() {
            if index > 0 { XCTAssertGreaterThanOrEqual(pair.1 - pair.0, .milliseconds(index == 1 ? 35 : 75)) }
        }
    }

    func testSustainedDedicatedLinkEarnsImmediateRecoveryAndNewGrace() async {
        var timings = fast
        timings.grace = .milliseconds(300)
        timings.healthyAfter = .milliseconds(60)
        timings.initialRetry = .seconds(1) // any delay would exhaust grace
        let attempts = Recorder()
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: timings, openLink: { _ in
            let attempt = attempts.increment()
            if attempt == 1 { throw TransportError.closedBeforeResponse }
            return Link { _, output in
                if attempt == 2 {
                    for _ in 0..<5 {
                        await output(.stdout(ByteBuffer(bytes: try Self.state("listening"))))
                        try await Task.sleep(for: .milliseconds(75))
                    }
                } else {
                    await output(.stdout(ByteBuffer(bytes: try Self.state("ended"))))
                }
            }
        }, stop: { XCTFail("A stable attachment should reset the budget") })
        await channel.start()
        var last: VoiceCallChannel.Event?
        for await event in channel.events { last = event }
        XCTAssertEqual(last, .ended("hangup"))
    }

    func testEndWhileDetachedUsesStopInsteadOfOpeningAnotherLink() async {
        let stopped = expectation(description: "stop RPC")
        stopped.assertForOverFulfill = true
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: fast, openLink: { _ in
            Link { _, _ in throw TransportError.closedBeforeResponse }
        }, stop: { stopped.fulfill() })
        await channel.start()
        var last: String?
        for await event in channel.events {
            if case .state(let state) = event, state.state == .reconnecting {
                await channel.hangup()
                await channel.hangup()
            }
            if case .ended(let reason) = event { last = reason }
        }
        XCTAssertEqual(last, "hangup")
        await fulfillment(of: [stopped], timeout: 1)
    }

    func testCitadelUsesSessionAndExplicitVoiceAttempts() async throws {
        var credentials = SSHCredentials(host: "box", username: "u", password: "p", remoteSocketPath: "")
        credentials.session = "work"
        let connection = SSHConnectionCore(credentials: credentials, hostKeyValidator: .acceptAnything(),
                                           connectTimeoutNanoseconds: 1_000_000)
        let attempts = Recorder()
        let backend = ExecBackend(
            execute: { _ in XCTFail("Unexpected exec"); throw TransportError.closedBeforeResponse },
            openLink: { _ in XCTFail("Unexpected open"); throw TransportError.closedBeforeResponse },
            openStreamLink: { _ in
                XCTFail("Voice must not use the stream's implicit fallback")
                return Link { _, _ in throw TransportError.closedBeforeResponse }
            },
            openVoiceLink: { command, path in
                XCTAssertEqual(command, CitadelTransport.herdrCommand(["voice-attach", "--call"],
                                                                     payload: "id", session: "work"))
                let attempt = attempts.increment()
                XCTAssertEqual(path, attempt == 1 ? .shared : .dedicated)
                if attempt == 1 { throw TransportError.closedBeforeResponse }
                return Link { _, output in
                    await output(.stdout(ByteBuffer(bytes: try Self.state("ended"))))
                }
            })
        let client = HerdrClient(transport: CitadelTransport(credentials: credentials, connection: connection,
                                                              backend: backend))
        guard #available(macOS 15.0, *) else {
            XCTAssertFalse(client.canMakeVoiceCalls)
            do {
                _ = try await client.voiceCallStart(target: "demo")
                XCTFail("Started a call on macOS 14")
            } catch VoiceCallError.unsupported {}
            return
        }
        XCTAssertTrue(client.canMakeVoiceCalls)
        let channel = try await client.voiceCallChannel(callID: "id", version: "2")
        var events: [VoiceCallChannel.Event] = []
        for await event in channel.events { events.append(event) }
        XCTAssertEqual(events.count, 2)
        guard case .state(let state) = events.first else { return XCTFail("Missing reconnect") }
        XCTAssertEqual(state.state, .reconnecting)
        XCTAssertEqual(events.last, .ended("hangup"))
        for id in ["can't", "a.b", "空", String(repeating: "x", count: 65)] {
            do {
                _ = try await client.voiceCallChannel(callID: id, version: "2")
                XCTFail("Expected invalid call ID to be rejected before exec")
            } catch TransportError.machineCommandFailed {}
        }
        XCTAssertEqual(attempts.value, 2)
    }

    private func voiceClient(open: @escaping @Sendable (String, VoiceCallChannel.LinkPath) async throws -> RequestChannelLink) -> HerdrClient {
        var credentials = SSHCredentials(host: "box", username: "u", password: "p", remoteSocketPath: "")
        credentials.session = "work"
        let connection = SSHConnectionCore(credentials: credentials, hostKeyValidator: .acceptAnything(),
                                           connectTimeoutNanoseconds: 1_000_000)
        let backend = ExecBackend(
            execute: { _ in XCTFail("Shared exec"); throw TransportError.closedBeforeResponse },
            openLink: { _ in XCTFail("Shared bridge"); throw TransportError.closedBeforeResponse },
            openStreamLink: { _ in
                XCTFail("Shared stream")
                return Link { _, _ in throw TransportError.closedBeforeResponse }
            }, openVoiceLink: open)
        return HerdrClient(transport: CitadelTransport(credentials: credentials, connection: connection, backend: backend))
    }

    func testLostAckStopsOriginalSessionOverFreshSSHAndRetriesSilentRPCOnce() async throws {
        guard #available(macOS 15.0, *) else { return }
        let attempts = Recorder()
        let closed = expectation(description: "silent SSH link cancelled")
        let client = voiceClient { command, path in
            if command.contains("voice-attach") {
                XCTAssertEqual(path, .shared)
                return Link { stdin, output in
                    await output(.stdout(ByteBuffer(bytes: try Self.state("listening"))))
                    for await bytes in stdin where String(buffer: bytes).contains("hangup") { return }
                }
            }
            XCTAssertEqual(path, .dedicated)
            XCTAssertTrue(command.contains("--session work api-bridge"))
            let payload = try XCTUnwrap(command.split(separator: "'").last)
            let data = try XCTUnwrap(Data(base64Encoded: String(payload)))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["method"] as? String, "voice.call.stop")
            XCTAssertEqual(json["params"] as? [String: String], ["call_id": "id"])
            let attempt = attempts.increment()
            return Link { stdin, output in
                if attempt == 1 {
                    for await _ in stdin {}
                    closed.fulfill()
                } else {
                    XCTAssertEqual(attempt, 2)
                    await output(.stdout(ByteBuffer(string: #"{"result":{"call_id":"id","#)))
                    await output(.stdout(ByteBuffer(string: #""state":"ended"}}"# + "\n")))
                    for await _ in stdin {} // A complete reply needn't wait for EOF.
                }
            }
        }
        let channel = try await client.voiceCallChannel(callID: "id", version: "1")
        var iterator = channel.events.makeAsyncIterator()
        guard case .state = await iterator.next() else { return XCTFail("Missing attachment") }
        let start = ContinuousClock.now
        let confirmed = await channel.hangup()
        XCTAssertTrue(confirmed)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .seconds(12))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(16))
        await fulfillment(of: [closed], timeout: 1)
        XCTAssertEqual(attempts.value, 2)
    }

    func testVoiceControlsNeverBorrowSharedSSHOrReplayStart() async throws {
        guard #available(macOS 15.0, *) else { return }
        let attempts = Recorder()
        let client = voiceClient { _, path in
            XCTAssertEqual(path, .dedicated)
            _ = attempts.increment()
            throw TransportError.closedBeforeResponse
        }
        do {
            _ = try await client.voiceCallStart(target: "demo")
            XCTFail("Expected failed start")
        } catch TransportError.closedBeforeResponse {}
        do {
            _ = try await client.voiceCallStatus(callID: "id")
            XCTFail("Expected failed status")
        } catch TransportError.closedBeforeResponse {}
        do {
            try await client.voiceCallStop(callID: "id")
            XCTFail("Expected failed stop")
        } catch TransportError.closedBeforeResponse {}
        XCTAssertEqual(attempts.value, 4) // one start, one status, two stops
    }

    func testStopRetriesTruncatedBridgeOutputButNotHostRefusal() async throws {
        guard #available(macOS 15.0, *) else { return }
        for first in [#"{"result":{"call_"#, #"{"error":{"code":"transport_error","message":"lost"}}"#] {
            let opens = Recorder()
            let client = voiceClient { _, path in
                XCTAssertEqual(path, .dedicated)
                let reply = opens.increment() == 1 ? first : #"{"result":{"call_id":"id","state":"ended"}}"#
                return Link { _, output in await output(.stdout(ByteBuffer(string: reply))) }
            }
            try await client.voiceCallStop(callID: "id")
            XCTAssertEqual(opens.value, 2)
        }
        let opens = Recorder()
        let client = voiceClient { _, path in
            XCTAssertEqual(path, .dedicated)
            _ = opens.increment()
            return Link { _, output in
                let reply = #"{"error":{"code":"denied","message":"refused"}}"#
                await output(.stdout(ByteBuffer(string: reply)))
            }
        }
        do {
            try await client.voiceCallStop(callID: "id")
            XCTFail("Ignored refusal")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "denied")
        }
        XCTAssertEqual(opens.value, 1)
    }

    func testUnacknowledgedHangupSharesFallbackFailureWithLateCaller() async {
        var timings = fast
        timings.hangupAck = .milliseconds(40)
        let stops = Recorder()
        let channel = VoiceCallChannel(callID: "id", version: "1", timings: timings, openLink: { _ in
            Link { stdin, output in
                await output(.stdout(ByteBuffer(bytes: try Self.state("listening"))))
                for await _ in stdin {}
            }
        }, stop: {
            XCTAssertEqual(stops.increment(), 1)
            throw TransportError.closedBeforeResponse
        })
        await channel.start()
        var events = channel.events.makeAsyncIterator()
        guard case .state = await events.next() else { return XCTFail("Missing attachment") }
        let confirmed = await channel.hangup()
        let repeated = await channel.hangup()
        XCTAssertFalse(confirmed)
        XCTAssertFalse(repeated)
        XCTAssertNil(channel.microphone.captureGeneration)
    }

    @MainActor func testDelayedMuteSnapshotCannotAcknowledgeLostMuteAcrossReattach() async throws {
        let attempts = Recorder()
        let (mutedAgain, resume) = AsyncStream<Void>.makeStream()
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: fast, openLink: { _ in
            let first = attempts.increment() == 1
            return Link { stdin, output in
                var decoder = VoiceCallFrame.Decoder()
                for await bytes in stdin {
                    for frame in try decoder.append(Data(bytes.readableBytesView)) {
                        XCTAssertEqual(frame.kind, .control)
                        let object = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
                        let op = try XCTUnwrap(object?["op"] as? String)
                        if op == "ping" { continue }
                        if op == "hello" {
                            let snapshot = try Self.state(first ? "muted" : "listening", muted: first)
                            await output(.stdout(ByteBuffer(bytes: snapshot)))
                        } else if !first {
                            XCTAssertEqual(op, "mute") // even inside the 500 ms repair window
                            await output(.stdout(ByteBuffer(bytes: try Self.state("ended"))))
                            return
                        } else if op == "mute" {
                            await output(.stdout(ByteBuffer(bytes: try Self.state("thinking", muted: true))))
                        } else {
                            XCTAssertEqual(op, "unmute")
                            await output(.stdout(ByteBuffer(bytes: try Self.state("speaking"))))
                            for await _ in mutedAgain {}
                            // A periodic snapshot predating the unmute arrives.
                            // Drop before the host can read the final mute.
                            await output(.stdout(ByteBuffer(bytes: try Self.state("muted", muted: true))))
                            return
                        }
                    }
                }
            }
        }, stop: { XCTFail("Host ended the call") })
        channel.mute()
        let source = Source()
        source.bind(to: channel.microphone)
        await channel.start()
        var phases: [VoiceCallPhase] = []
        var ending: String?
        for await event in channel.events {
            if case .ended(let reason) = event { ending = reason }
            guard case .state(let state) = event else { continue }
            phases.append(state.state)
            if state.state == .thinking {
                channel.unmute()
                XCTAssertNotNil(channel.microphone.captureGeneration)
                continue
            }
            if state.state == .speaking {
                channel.mute()
                resume.finish()
            }
            XCTAssertTrue(channel.microphone.localMuteIntent)
            XCTAssertNil(channel.microphone.captureGeneration)
        }
        XCTAssertEqual(phases, [.muted, .thinking, .speaking, .muted, .reconnecting, .listening])
        XCTAssertEqual(ending, "hangup")
    }

    @MainActor func testHostMuteDisagreementIsRateLimitedAndNeverClosesLocalInput() async {
        let link = Link { stdin, output in
            let mismatch = try Self.state("muted", muted: true)
            var decoder = VoiceCallFrame.Decoder()
            var repairs = 0
            for await bytes in stdin {
                for frame in try decoder.append(Data(bytes.readableBytesView)) {
                    let object = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
                    switch object?["op"] as? String {
                    case "hello":
                        await output(.stdout(ByteBuffer(bytes: mismatch + mismatch + mismatch)))
                    case "unmute":
                        repairs += 1
                        if repairs == 1 {
                            try await Task.sleep(for: .milliseconds(550))
                            await output(.stdout(ByteBuffer(bytes: mismatch)))
                        }
                    case "hangup":
                        XCTAssertEqual(repairs, 2)
                        await output(.stdout(ByteBuffer(bytes: try Self.state("ended"))))
                        return
                    case "ping": break
                    default: XCTFail("Unexpected control")
                    }
                }
            }
        }
        let channel = VoiceCallChannel(callID: "id", version: "2",
                                       openLink: { _ in link }, stop: { XCTFail("Host ended the call") })
        let source = Source()
        source.bind(to: channel.microphone)
        await channel.start()
        var snapshots = 0
        for await event in channel.events {
            guard case .state(let state) = event else { continue }
            XCTAssertEqual(state.muted, true)
            await source.waitForCapture(channel.microphone)
            XCTAssertFalse(channel.microphone.localMuteIntent)
            XCTAssertNotNil(channel.microphone.captureGeneration)
            snapshots += 1
            if snapshots == 4 { await channel.hangup() }
        }
        XCTAssertEqual(snapshots, 4)
    }

    @MainActor func testMutedDuringReconnectIsSentBeforeFreshMic() async {
        let count = Recorder()
        let (ready, gate) = AsyncStream<Void>.makeStream()
        let channel = VoiceCallChannel(callID: "id", version: "2", timings: fast, openLink: { _ in
            let attempt = count.increment()
            return Link { stdin, output in
                if attempt == 1 { return }
                for await _ in ready {}
                var decoder = VoiceCallFrame.Decoder()
                for await chunk in stdin {
                    for frame in try decoder.append(Data(chunk.readableBytesView)) {
                        XCTAssertEqual(frame.kind, .control)
                        let object = try JSONSerialization.jsonObject(with: frame.payload) as? [String: String]
                        if object?["op"] == "hello" {
                            await output(.stdout(ByteBuffer(bytes: try Self.state("listening"))))
                        } else {
                            XCTAssertEqual(object?["op"], "mute")
                            await output(.stdout(ByteBuffer(bytes: try Self.state("ended"))))
                            return
                        }
                    }
                }
            }
        }, stop: {})
        let source = Source()
        source.bind(to: channel.microphone)
        await channel.start()
        var last: String?
        for await event in channel.events {
            if case .state(let state) = event {
                if state.state == .reconnecting {
                    channel.mute()
                    gate.finish()
                }
                XCTAssertNil(channel.microphone.captureGeneration)
            }
            if case .ended(let reason) = event { last = reason }
        }
        XCTAssertEqual(last, "hangup")
    }

    func testProtocolErrorsStopOriginalCallEvenDuringHangup() async throws {
        let wrongID = Data(#"{"v":1,"call_id":"other","state":"ended"}"#.utf8)
        let cases = [
            (Data([0x41, 1, 0, 16, 0]), "error:invalid voice frame"),
            (try VoiceCallFrame(kind: .state, payload: wrongID).encoded(), "error:wrong call"),
            (try VoiceCallFrame(kind: .mic, payload: Data(count: 2)).encoded(), "error:unexpected voice frame"),
            (try VoiceCallFrame(kind: .control, payload: Data()).encoded(), "error:unexpected voice frame")
        ]
        for (index, pair) in cases.enumerated() {
            let (bytes, reason) = pair
            let stopped = expectation(description: "stop RPC \(index)")
            stopped.assertForOverFulfill = true
            let channel = VoiceCallChannel(callID: "id", version: "2", timings: fast, openLink: { _ in
                Link { stdin, output in
                    if index == 0 {
                        var input = stdin.makeAsyncIterator()
                        _ = await input.next() // hello
                        await output(.stdout(ByteBuffer(bytes: try Self.state("listening"))))
                        _ = await input.next() // initial unmute
                        _ = await input.next() // hangup
                    }
                    await output(.stdout(ByteBuffer(bytes: bytes)))
                }
            }, stop: { stopped.fulfill() })
            await channel.start()
            var endings: [String?] = []
            for await event in channel.events {
                if case .state = event { await channel.hangup() }
                if case .ended(let value) = event { endings.append(value) }
            }
            XCTAssertEqual(endings, [reason])
            await fulfillment(of: [stopped], timeout: 1)
        }
    }
}
