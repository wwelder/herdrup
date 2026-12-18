import Foundation
import XCTest
@testable import HerdrKit

final class VoiceCallTests: XCTestCase {
    func testFrameRoundTripAndWireOrder() throws {
        // The probe's 180 ms speaker frame, followed by one 20 ms mic frame.
        let audio = try VoiceCallFrame(kind: .audio, payload: Data(repeating: 0xD3, count: 8640))
        let mic = try VoiceCallFrame(kind: .mic, payload: Data(count: 640))
        XCTAssertEqual(Array(audio.encoded().prefix(5)), [0x41, 0xC0, 0x21, 0, 0])
        XCTAssertEqual(Array(mic.encoded().prefix(5)), [0x4D, 0x80, 2, 0, 0])
        let frames = try [audio, mic, VoiceCallFrame(kind: .state, payload: Data("字幕".utf8)),
                          VoiceCallFrame(kind: .control, payload: Data(#"{"op":"mute"}"#.utf8)),
                          VoiceCallFrame(kind: .pong, payload: Data())]
        var decoder = VoiceCallFrame.Decoder()
        XCTAssertEqual(try decoder.append(frames.reduce(into: Data()) { $0.append($1.encoded()) }), frames)
    }

    func testPartialHeaderAndPayloadAcrossReads() throws {
        let first = try VoiceCallFrame(kind: .audio, payload: Data([0, 0xFF, 0x53, 13, 10, 0]))
        let second = try VoiceCallFrame(kind: .state, payload: Data("hello".utf8))
        let bytes = first.encoded() + second.encoded()
        for split in 0...bytes.count {
            var decoder = VoiceCallFrame.Decoder()
            let a = try decoder.append(bytes.prefix(split))
            let b = try decoder.append(bytes.dropFirst(split))
            XCTAssertEqual(a + b, [first, second])
        }
        var decoder = VoiceCallFrame.Decoder()
        XCTAssertEqual(try bytes.flatMap { try decoder.append(Data([$0])) }, [first, second])
    }

    func testFrameLimitsCheckedOnHeaderAlone() throws {
        var decoder = VoiceCallFrame.Decoder()
        let largest = try VoiceCallFrame(kind: .audio, payload: Data(count: 1_048_576))
        XCTAssertEqual(try decoder.append(largest.encoded()), [largest])
        XCTAssertThrowsError(try decoder.append(Data([0x41, 1, 0, 16, 0]))) {
            XCTAssertEqual($0 as? VoiceCallFrame.Failure, .oversized)
        }
        XCTAssertThrowsError(try VoiceCallFrame(kind: .state, payload: Data(count: 1_048_577)))
        for size in [2, 640, 3_200] {
            XCTAssertNoThrow(try VoiceCallFrame(kind: .mic, payload: Data(count: size)))
        }
        for size in [0, 1, 3_199, 3_201, 3_202, 65_536] {
            XCTAssertThrowsError(try VoiceCallFrame(kind: .mic, payload: Data(count: size)))
        }
        var mic = VoiceCallFrame.Decoder()
        XCTAssertThrowsError(try mic.append(Data([0x4D, 0x82, 0x0C, 0, 0]))) // 3,202
    }

    func testCallIDUsesOnlyHostASCIIAlphabetAndLength() {
        for id in ["a", "AZaz09_-", String(repeating: "X", count: 64)] {
            XCTAssertTrue(VoiceCallID.isValid(id))
        }
        for id in ["", "a b", "x.y", "a/b", "é", "０", "x\n", "a\0b", String(repeating: "X", count: 65)] {
            XCTAssertFalse(VoiceCallID.isValid(id))
        }
    }

    func testStateAndShortEndFrame() throws {
        func decode(_ json: String) throws -> VoiceCallState {
            try JSONDecoder().decode(VoiceCallState.self, from: Data(json.utf8))
        }
        let json = #"""
        {"v":1,"call_id":"c","pane_id":"w2:p3","agent":"demo","state":"listening","muted":false,
        "user_caption":"Hello","agent_caption":"Hi","elapsed_ms":1234,"mic_rate":16000,"speaker_rate":24000,"reason":null}
        """#
        let state = try decode(json)
        XCTAssertEqual(state.state, .listening)
        XCTAssertEqual(state.callID, "c")
        XCTAssertEqual(state.paneID, "w2:p3")
        XCTAssertEqual(state.agent, "demo")
        XCTAssertEqual(state.muted, false)
        XCTAssertEqual(state.userCaption, "Hello")
        XCTAssertEqual(state.agentCaption, "Hi")
        XCTAssertEqual(state.elapsedMs, 1234)
        XCTAssertEqual(state.micRate, 16000)
        XCTAssertEqual(state.speakerRate, 24000)
        XCTAssertNil(state.reason)
        XCTAssertEqual(try JSONDecoder().decode(VoiceCallState.self, from: JSONEncoder().encode(state)), state)
        XCTAssertEqual(try decode(json.replacingOccurrences(of: "listening", with: "future")).state, .unknown)
        let end = try decode(#"{"v":1,"call_id":"c","state":"ended","reason":"no_such_call"}"#)
        XCTAssertEqual(end.state, .ended)
        XCTAssertEqual(end.reason, "no_such_call")
    }

    func testVoiceNoteAndFallbacks() throws {
        func note(_ extra: String, source: String = "other") throws -> TranscriptNote {
            let json = #"{"id":"n","kind":"note","source":"\#(source)","title":"Voice call","body":"hello"\#(extra)}"#
            let entry = try JSONDecoder().decode(TranscriptEntry.self, from: Data(json.utf8))
            guard case .note(let note) = entry.kind else { throw TestFailure() }
            return note
        }
        let call = try note(#"""
        ,"voice_lines":[{"role":"user","at":"2026-12-17T17:59:55-08:00","text":"Hello, how can I help you today?"},
        {"role":"talker","at":"2026-12-17T18:00:01-08:00","text":"One. Two.-"}]
        """#)
        XCTAssertEqual(call.source, .other)
        XCTAssertTrue(call.isVoiceCall)
        XCTAssertEqual(call.voiceLines?.map(\.role), [.user, .talker])
        XCTAssertEqual(call.voiceLines?.first?.at, "2026-12-17T17:59:55-08:00")
        XCTAssertEqual(call.voiceLines?.last?.text, "One. Two.-")
        XCTAssertEqual(call.voiceText, "Hello, how can I help you today?\nOne. Two.-")
        let literal = try note(#","voice_lines":[{"role":"talker","at":"2026-12-17T18:00:01Z","text":"**One. Two.-**"}]"#)
        let row = TranscriptSearchRow(id: "n", text: literal.voiceText)
        XCTAssertEqual(TranscriptSearch.search([row], query: "**One. Two.-**").hits.count, 1)
        XCTAssertTrue(TranscriptSearch.search([row], query: "hello").hits.isEmpty)
        XCTAssertTrue(TranscriptSearch.search([row], query: "Voice call").hits.isEmpty)
        let empty = try note(#","voice_lines":[]"#)
        XCTAssertTrue(empty.isVoiceCall)
        XCTAssertEqual(empty.voiceText, "hello")
        let legacy = try note("", source: "voice_call")
        XCTAssertTrue(legacy.isVoiceCall)
        XCTAssertEqual(legacy.voiceText, "hello")
        XCTAssertEqual(TranscriptNote(source: .other, title: "Voice call", body: "", voiceLines: []).voiceText,
                       "Voice call")
        XCTAssertFalse(try note("").isVoiceCall)
        XCTAssertEqual(try note(#","voice_lines":[{"role":"new"}]"#).body, "hello")
        XCTAssertEqual(try note("", source: "future").source, .other)
    }

    private struct TestFailure: Error {}

    private struct Reply: VoiceCallTransport {
        let method: String
        let params: [String: String]
        let response: String
        var supportsVoiceCalls = true

        func voiceCallChannel(callID: String, version: String,
                              stop: @escaping @Sendable () async throws -> Void) async throws -> VoiceCallChannel {
            XCTFail("Unexpected voice attachment")
            throw TestFailure()
        }

        func roundTrip(_ requestLine: String) async throws -> String {
            XCTFail("Shared RPC")
            throw TestFailure()
        }

        func voiceControlRoundTrip(_ requestLine: String) async throws -> String {
            let request = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any]
            XCTAssertEqual(request?["method"] as? String, method)
            XCTAssertEqual(request?["params"] as? [String: String], params)
            return response
        }

        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            XCTFail("Unexpected stream")
            return AsyncThrowingStream { $0.finish() }
        }
    }

    func testReadOnlyTransportRefusesBeforeStartOrAttach() async throws {
        let client = HerdrClient(transport: Reply(method: "no RPC", params: [:], response: "",
                                                  supportsVoiceCalls: false))
        XCTAssertFalse(client.canMakeVoiceCalls)
        do {
            _ = try await client.voiceCallStart(target: "demo")
            XCTFail("Started without duplex stdin")
        } catch VoiceCallError.unsupported {}
        do {
            _ = try await client.voiceCallChannel(callID: "c", version: "2")
            XCTFail("Attached without duplex stdin")
        } catch VoiceCallError.unsupported {}
    }

    func testCallMethods() async throws {
        func client(_ method: String, _ params: [String: String], _ result: String) -> HerdrClient {
            HerdrClient(transport: Reply(method: method, params: params, response: #"{"id":"x","result":\#(result)}"#))
        }
        let start = client("voice.call.start", ["target": "demo"], #"""
        {"call_id":"c","pane_id":"w1:p1","agent":"demo","port":47130,"state":"starting",
        "attach":["herdr","voice-attach","--call","c"]}
        """#)
        let call = try await start.voiceCallStart(target: "demo")
        XCTAssertEqual(call.callID, "c")
        XCTAssertEqual(call.attach, ["herdr", "voice-attach", "--call", "c"])
        let stop = client("voice.call.stop", ["call_id": "c"], #"{"call_id":"c","state":"ended"}"#)
        let stopped = try await stop.voiceCallStop(callID: "c")
        XCTAssertEqual(stopped.state, .ended)
        let status = client("voice.call.status", [:], #"""
        {"calls":[{"v":1,"call_id":"c","pane_id":"w1:p1","agent":"demo","port":47130,"pid":42,
        "state":"speaking","attached":true,"muted":false,"started_unix_ms":1670000000000,"ended_unix_ms":null,"reason":null}],
        "port":47130}
        """#)
        let list = try await status.voiceCallStatus()
        XCTAssertEqual(list.calls.first?.startedUnixMs, 1_670_000_000_000)
        XCTAssertEqual(list.calls.first?.state, .speaking)
        let filtered = client("voice.call.status", ["call_id": "gone"], #"{"calls":[],"port":47130}"#)
        _ = try await filtered.voiceCallStatus(callID: "gone")
    }

    func testStopRequiresMatchingTerminalReply() async throws {
        for result in [#"{"call_id":"other","state":"ended"}"#, #"{"call_id":"c","state":"listening"}"#] {
            let reply = Reply(method: "voice.call.stop", params: ["call_id": "c"], response: #"{"result":\#(result)}"#)
            do {
                try await HerdrClient(transport: reply).voiceCallStop(callID: "c")
                XCTFail("Accepted an unconfirmed stop")
            } catch VoiceCallError.unconfirmedHangup {}
        }
    }

    func testMalformedStartStopsOnlyTheAllocatedCallBeforeThrowing() async throws {
        actor Host: VoiceCallTransport {
            let supportsVoiceCalls = true
            let result: String
            private(set) var stops: [String] = []
            init(_ result: String) { self.result = result }

            func roundTrip(_ line: String) async throws -> String {
                XCTFail("Shared RPC")
                throw TestFailure()
            }
            func voiceControlRoundTrip(_ line: String) async throws -> String {
                let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                switch request?["method"] as? String {
                case "voice.call.start": return #"{"result":\#(result)}"#
                case "voice.call.stop":
                    let params = try XCTUnwrap(request?["params"] as? [String: String])
                    stops.append(try XCTUnwrap(params["call_id"]))
                    return #"{"result":{"call_id":"allocated","state":"ended"}}"#
                default: throw TestFailure()
                }
            }

            nonisolated func stream(_ line: String) -> AsyncThrowingStream<String, Error> {
                XCTFail("Unexpected stream")
                return AsyncThrowingStream { $0.finish() }
            }

            func voiceCallChannel(callID: String, version: String,
                                  stop: @escaping @Sendable () async throws -> Void) async throws -> VoiceCallChannel {
                XCTFail("Unexpected attachment")
                throw TestFailure()
            }
        }

        let start = #""call_id":"allocated","pane_id":"w1:p1","agent":"demo","port":47130,"state":"starting""#
        for (result, expected) in [
            ("{" + start + "}", ["allocated"]),
            ("{" + start + #","attach":[123]}"#, ["allocated"]),
            (#"{"call_id":"allocated","attach":[]}"#, ["allocated"]),
            (#"{"call_id":""}"#, []),
            (#"{"call_id":"bad/id"}"#, []),
            (#"{"agent":"demo"}"#, [])
        ] {
            let host = Host(result)
            do {
                _ = try await HerdrClient(transport: host).voiceCallStart(target: "demo")
                XCTFail("Accepted malformed start metadata")
            } catch is DecodingError {}
            let stopped = await host.stops
            XCTAssertEqual(stopped, expected)
        }
    }

    func testVoiceErrorsKeepBusyData() async {
        let cases: [String: VoiceCallError] = [
            "voice_not_agy": .notAgy, "voice_needs_restart": .needsRestart, "voice_port_in_use": .portInUse,
            "voice_busy": .busy(activeCallID: "active", activePaneID: "w1:p3")
        ]
        for (code, expected) in cases {
            let reply = Reply(method: "voice.call.start", params: ["target": "demo"], response: #"""
            {"error":{"code":"\#(code)","message":"no","data":{"active_call_id":"active","active_pane_id":"w1:p3"}}}
            """#)
            do {
                _ = try await HerdrClient(transport: reply).voiceCallStart(target: "demo")
                XCTFail("Expected \(code)")
            } catch {
                XCTAssertEqual(error as? VoiceCallError, expected)
            }
        }
    }

    /// The call button needs `voice_call` (wwelder/herdr#40); older servers decode false.
    func testVoiceCallCapabilityDecodesAndDefaultsOff() throws {
        let on = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{"voice_call":true}"#.utf8))
        XCTAssertTrue(on.voiceCall)
        let old = try JSONDecoder().decode(ServerCapabilities.self, from: Data("{}".utf8))
        XCTAssertFalse(old.voiceCall)
    }

    func testVoiceGateRecoversAndTracksDaemonChangesOnSameClient() async throws {
        actor Probe: VoiceCallTransport {
            let supportsVoiceCalls = true
            private var attempts = 0
            func voiceControlRoundTrip(_ line: String) async throws -> String { throw TestFailure() }
            func roundTrip(_ requestLine: String) async throws -> String {
                attempts += 1
                if attempts == 1 { throw TransportError.closedBeforeResponse }
                if attempts == 2 { try await Task.sleep(for: .seconds(10)) }
                let on = attempts == 3
                return #"{"id":"p","result":{"type":"pong","capabilities":{"voice_call":\#(on)}}}"#
            }
            nonisolated func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
                XCTFail("Unexpected stream")
                return AsyncThrowingStream { $0.finish() }
            }
            func voiceCallChannel(callID: String, version: String,
                                  stop: @escaping @Sendable () async throws -> Void) async throws -> VoiceCallChannel {
                throw TestFailure()
            }
        }
        let client = HerdrClient(transport: Probe())
        do {
            _ = try await client.voiceCallAvailable(listed: nil)
            XCTFail("Failed ping must not stick")
        } catch TransportError.closedBeforeResponse {}
        let start = ContinuousClock.now
        do {
            _ = try await client.voiceCallAvailable(listed: nil)
            XCTFail("A stalled optional ping must time out")
        } catch is DeadlineExceeded {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(4))
        let recovered = try await client.voiceCallAvailable(listed: nil)
        XCTAssertTrue(recovered)
        let off = try JSONDecoder().decode(ServerCapabilities.self, from: Data("{}".utf8))
        let listed = try await client.voiceCallAvailable(listed: off)
        XCTAssertFalse(listed)
        let downgraded = try await client.voiceCallAvailable(listed: nil)
        XCTAssertFalse(downgraded)
        let on = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{"voice_call":true}"#.utf8))
        let upgraded = try await client.voiceCallAvailable(listed: on)
        XCTAssertTrue(upgraded)
    }
}
