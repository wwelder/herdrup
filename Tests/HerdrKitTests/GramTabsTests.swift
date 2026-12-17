import XCTest
@testable import HerdrKit

/// Gram's orchestrator tabs, and server-side `agent.prompt_into_empty_box` capability negotiation
/// and refusal handling.
final class GramTabsTests: XCTestCase {
    func testTabsKeepTheFileOrderAndDefaultTheAgentToTheName() throws {
        let tabs = try OrchestratorTab.parse(Data("""
        [{"name":"fleet","agent":"orchestrator"},{"name":"safety","machine":"r2"},
         {"name":" "},{"name":"safety","machine":"mini1"}]
        """.utf8))
        XCTAssertEqual(tabs.map(\.name), ["fleet", "safety"], "blank and repeated names are dropped")
        XCTAssertEqual(tabs.map(\.agentName), ["orchestrator", "safety"])
        XCTAssertEqual(tabs.map(\.machine), [nil, "r2"])
        XCTAssertThrowsError(try OrchestratorTab.parse(Data(#"{"name":"fleet"}"#.utf8)))
    }

    // MARK: - agent.prompt_into_empty_box capability negotiation & refusals

    private final class ScriptedTransport: HerdrTransport, @unchecked Sendable {
        private let lock = NSLock()
        private let handler: (String, String) throws -> String
        private(set) var methods: [String] = []
        private(set) var requests: [String] = []

        init(_ handler: @escaping (String, String) throws -> String) {
            self.handler = handler
        }

        func roundTrip(_ requestLine: String) async throws -> String {
            let data = Data(requestLine.utf8)
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let method = obj?["method"] as? String ?? ""
            lock.withLock {
                methods.append(method)
                requests.append(requestLine)
            }
            return try handler(method, requestLine)
        }

        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    private static let fullCapabilitiesPong =
        #"{"id":"x","result":{"type":"pong","version":"0.9.5","protocol":22,"capabilities":{"agent_prompt_into_empty_box":true,"agent_prompt_into_empty_box_agents":["claude","codex","agy"]}}}"#

    private static let ownerBrowserCapabilitiesPong =
        #"{"id":"x","result":{"type":"pong","version":"0.9.5","protocol":22,"capabilities":{"owner_browser_origin":true,"agent_prompt_into_empty_box":true,"agent_prompt_into_empty_box_agents":["claude","codex","agy"]}}}"#

    private static let guestCapabilitiesPong =
        #"{"id":"x","result":{"type":"pong","version":"0.9.5","protocol":22,"capabilities":{"agent_transcript":true,"agent_prompt_into_empty_box":true,"agent_prompt_into_empty_box_agents":["claude","codex","agy"]}}}"#

    private static let emptyAgentsCapabilitiesPong =
        #"{"id":"x","result":{"type":"pong","version":"0.9.5","protocol":22,"capabilities":{"agent_prompt_into_empty_box":true,"agent_prompt_into_empty_box_agents":[]}}}"#

    private static let missingAgentsCapabilitiesPong =
        #"{"id":"x","result":{"type":"pong","version":"0.9.5","protocol":22,"capabilities":{"agent_prompt_into_empty_box":true}}}"#

    private static let olderPong =
        #"{"id":"x","result":{"type":"pong","version":"0.9.4","protocol":22,"capabilities":{"agent_transcript":true}}}"#

    private static let minimalGuestPong =
        #"{"id":"x","result":{"type":"pong"}}"#

    private static let promptedReply =
        #"{"id":"x","result":{"type":"agent_prompted","agent":{"pane_id":"w1:p1","agent":"agy","agent_status":"working"},"delivery":"submitted"}}"#

    func testCapabilitiesDecodeAcrossDirectOwnerBrowserAndGuestPings() async throws {
        for pong in [Self.fullCapabilitiesPong, Self.ownerBrowserCapabilitiesPong, Self.guestCapabilitiesPong] {
            let t = ScriptedTransport { method, _ in
                XCTAssertEqual(method, "ping")
                return pong
            }
            let caps = try await HerdrClient(transport: t).serverCapabilities()
            XCTAssertEqual(caps?.agentPromptIntoEmptyBox, true)
            XCTAssertEqual(caps?.agentPromptIntoEmptyBoxAgents, ["claude", "codex", "agy"])
            XCTAssertEqual(caps?.supportsPromptIntoEmptyBox(for: "agy"), true)
            XCTAssertEqual(caps?.supportsPromptIntoEmptyBox(for: "claude"), true)
            XCTAssertEqual(caps?.supportsPromptIntoEmptyBox(for: "Claude Code"), true)
            XCTAssertEqual(caps?.supportsPromptIntoEmptyBox(for: "claude-code"), true)
            XCTAssertEqual(caps?.supportsPromptIntoEmptyBox(for: "codex"), true)
            XCTAssertEqual(caps?.supportsPromptIntoEmptyBox(for: "codex-unlisted"), false)
            XCTAssertEqual(caps?.supportsPromptIntoEmptyBox(for: "omp"), false)
            XCTAssertEqual(caps?.supportsPromptIntoEmptyBox(for: nil), false)
        }

        let older = ScriptedTransport { _, _ in Self.olderPong }
        let olderCaps = try await HerdrClient(transport: older).serverCapabilities()
        XCTAssertEqual(olderCaps?.agentPromptIntoEmptyBox, false)
        XCTAssertEqual(olderCaps?.agentPromptIntoEmptyBoxAgents, [])
        XCTAssertEqual(olderCaps?.supportsPromptIntoEmptyBox(for: "agy"), false)

        let minimal = ScriptedTransport { _, _ in Self.minimalGuestPong }
        let minimalCaps = try await HerdrClient(transport: minimal).serverCapabilities()
        XCTAssertNil(minimalCaps)
    }

    func testGuardedPromptUsesPromptIntoEmptyBoxForAdvertisedAgentsWithoutAgentRead() async throws {
        for kind in ["agy", "claude", "codex"] {
            let t = ScriptedTransport { method, _ in
                switch method {
                case "ping": return Self.fullCapabilitiesPong
                case "agent.prompt_into_empty_box": return Self.promptedReply
                default:
                    XCTFail("unexpected RPC \(method) for \(kind)")
                    return Self.promptedReply
                }
            }
            let client = HerdrClient(transport: t)
            let delivery = try await client.guardedPrompt(
                pane: "w1:p1", agentKind: kind, text: "hello",
                waitUntil: HerdrClient.anyAgentStatus, timeoutMs: 6000)
            XCTAssertEqual(delivery, .submitted)
            XCTAssertEqual(t.methods, ["ping", "agent.prompt_into_empty_box"])
            XCTAssertFalse(t.methods.contains("agent.read"), "must never use client-side agent.read")
            XCTAssertTrue(t.requests[1].contains(#""timeout_ms":6000"#))
            XCTAssertTrue(t.requests[1].contains(#""text":"hello""#))

            // Second send reuses cached capabilities with no extra ping.
            _ = try await client.guardedPrompt(pane: "w1:p1", agentKind: kind, text: "again")
            XCTAssertEqual(t.methods, ["ping", "agent.prompt_into_empty_box", "agent.prompt_into_empty_box"])
        }
    }

    func testGuardedPromptFallsBackToAgentPromptWhenUnsupportedOrOlderServer() async throws {
        // Supported server, but agent kind not in agent_prompt_into_empty_box_agents (omp).
        let ompTransport = ScriptedTransport { method, _ in
            method == "ping" ? Self.fullCapabilitiesPong : Self.promptedReply
        }
        _ = try await HerdrClient(transport: ompTransport).guardedPrompt(
            pane: "w1:p1", agentKind: "omp", text: "hi")
        XCTAssertEqual(ompTransport.methods, ["ping", "agent.prompt"])

        // Older server without agent_prompt_into_empty_box capability: non-agy falls back to
        // agent.prompt, while previously guarded agy fails closed as input_box_unread.
        let olderClaude = ScriptedTransport { method, _ in
            method == "ping" ? Self.olderPong : Self.promptedReply
        }
        _ = try await HerdrClient(transport: olderClaude).guardedPrompt(
            pane: "w1:p1", agentKind: "claude", text: "hi")
        XCTAssertEqual(olderClaude.methods, ["ping", "agent.prompt"])

        let olderAgy = ScriptedTransport { method, _ in
            if method == "ping" { return Self.olderPong }
            XCTFail("older server without agent_prompt_into_empty_box must not send unguarded agy prompt")
            return Self.promptedReply
        }
        do {
            _ = try await HerdrClient(transport: olderAgy).guardedPrompt(
                pane: "w1:p1", agentKind: "agy", text: "hi")
            XCTFail("expected input_box_unread for agy on older server")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "input_box_unread")
            XCTAssertFalse(PromptRejection(error).mayHaveReachedAgent)
        }
        XCTAssertEqual(olderAgy.methods, ["ping"])

        // Minimal guest pong (no capabilities object at all).
        let minimalGuest = ScriptedTransport { method, _ in
            method == "ping" ? Self.minimalGuestPong : Self.promptedReply
        }
        _ = try await HerdrClient(transport: minimalGuest).guardedPrompt(
            pane: "w1:p1", agentKind: "claude", text: "hi")
        XCTAssertEqual(minimalGuest.methods, ["ping", "agent.prompt"])
    }

    func testGuardedPromptFailsClosedOnMissingAgentKindWhenServerGuardsPrompts() async throws {
        for pong in [Self.fullCapabilitiesPong, Self.emptyAgentsCapabilitiesPong, Self.missingAgentsCapabilitiesPong] {
            for missingKind in [nil, "", "   "] as [String?] {
                let t = ScriptedTransport { method, _ in
                    if method == "ping" { return pong }
                    XCTFail("must not send \(method) when agentKind is missing on a guarded server")
                    return Self.promptedReply
                }
                do {
                    _ = try await HerdrClient(transport: t).guardedPrompt(
                        pane: "w1:p1", agentKind: missingKind, text: "hi")
                    XCTFail("expected input_box_unread for missing agentKind")
                } catch let error as APIError {
                    XCTAssertEqual(error.code, "input_box_unread")
                    XCTAssertFalse(PromptRejection(error).mayHaveReachedAgent)
                }
                XCTAssertEqual(t.methods, ["ping"])
            }
        }
    }

    func testPromptIntoEmptyBoxRefusalsPropagateAndInvalidRequestFailsClosed() async throws {
        for code in ["input_box_has_text", "input_box_unread"] {
            let t = ScriptedTransport { method, _ in
                if method == "ping" { return Self.fullCapabilitiesPong }
                return #"{"id":"x","error":{"code":"\#(code)","message":"refused"}}"#
            }
            do {
                _ = try await HerdrClient(transport: t).guardedPrompt(
                    pane: "w1:p1", agentKind: "agy", text: "hi",
                    waitUntil: HerdrClient.anyAgentStatus, timeoutMs: 6000)
                XCTFail("expected \(code) to throw")
            } catch let error as APIError {
                XCTAssertEqual(error.code, code)
                XCTAssertFalse(PromptRejection(error).mayHaveReachedAgent)
            }
            XCTAssertEqual(t.methods, ["ping", "agent.prompt_into_empty_box"])
        }

        // Older server / remote node answering invalid_request (unknown variant) MUST fail
        // closed as input_box_unread and NEVER silently retry with unguarded agent.prompt.
        let unknownVariant = ScriptedTransport { method, _ in
            if method == "ping" { return Self.fullCapabilitiesPong }
            return #"{"id":"x","error":{"code":"invalid_request","message":"unknown variant `agent.prompt_into_empty_box`"}}"#
        }
        do {
            _ = try await HerdrClient(transport: unknownVariant).guardedPrompt(
                pane: "w1:p1", agentKind: "agy", text: "hi")
            XCTFail("invalid_request must fail closed as input_box_unread")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "input_box_unread")
            XCTAssertFalse(PromptRejection(error).mayHaveReachedAgent)
        }
        XCTAssertEqual(unknownVariant.methods, ["ping", "agent.prompt_into_empty_box"],
                       "must never fall back to agent.prompt after invalid_request")
    }

    func testGuardedPromptFailsClosedWhenCapabilityProbeFailsOrTimesOut() async throws {
        struct Boom: Error {}
        let transportErr = ScriptedTransport { method, _ in
            if method == "ping" { throw Boom() }
            XCTFail("must not send \(method) when capability probe fails")
            return Self.promptedReply
        }
        do {
            _ = try await HerdrClient(transport: transportErr).guardedPrompt(
                pane: "w1:p1", agentKind: "agy", text: "hi")
            XCTFail("expected input_box_unread when ping fails")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "input_box_unread")
            XCTAssertFalse(PromptRejection(error).mayHaveReachedAgent)
        }
        XCTAssertEqual(transportErr.methods, ["ping"])

        // Structured non-guest ping errors (timeout, transport_error, delivery_unknown) are
        // strictly pre-write and MUST map to input_box_unread rather than escaping or discarding drafts.
        for code in ["timeout", "transport_error", "delivery_unknown"] {
            let pingError = ScriptedTransport { method, _ in
                if method == "ping" {
                    return #"{"id":"x","error":{"code":"\#(code)","message":"ping failed"}}"#
                }
                XCTFail("must not send \(method) after ping \(code)")
                return Self.promptedReply
            }
            do {
                _ = try await HerdrClient(transport: pingError).guardedPrompt(
                    pane: "w1:p1", agentKind: "claude", text: "hi")
                XCTFail("expected input_box_unread when ping returns \(code)")
            } catch let error as APIError {
                XCTAssertEqual(error.code, "input_box_unread", "ping \(code) must map to input_box_unread")
                XCTAssertFalse(PromptRejection(error).mayHaveReachedAgent,
                               "ping \(code) must never discard drafts as uncertain delivery")
            }
            XCTAssertEqual(pingError.methods, ["ping"])
        }

        // Malformed ping result (missing "type":"pong") must fail closed rather than caching nil.
        let malformedPong = ScriptedTransport { method, _ in
            if method == "ping" { return #"{"id":"x","result":{}}"# }
            XCTFail("must not send \(method) after malformed pong")
            return Self.promptedReply
        }
        do {
            _ = try await HerdrClient(transport: malformedPong).guardedPrompt(
                pane: "w1:p1", agentKind: "claude", text: "hi")
            XCTFail("expected input_box_unread for malformed pong")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "input_box_unread")
            XCTAssertFalse(PromptRejection(error).mayHaveReachedAgent)
        }
        XCTAssertEqual(malformedPong.methods, ["ping"])

        // Pre-write guest access errors on ping propagate unchanged.
        for guestCode in ["guest_paused", "guest_revoked", "guest_forbidden", "host_offline"] {
            let guestError = ScriptedTransport { method, _ in
                if method == "ping" {
                    return #"{"id":"x","error":{"code":"\#(guestCode)","message":"guest error"}}"#
                }
                XCTFail("must not send \(method) when guest ping returns \(guestCode)")
                return Self.promptedReply
            }
            do {
                _ = try await HerdrClient(transport: guestError).guardedPrompt(
                    pane: "w1:p1", agentKind: "agy", text: "hi")
                XCTFail("expected \(guestCode)")
            } catch let error as APIError {
                XCTAssertEqual(error.code, guestCode)
                XCTAssertFalse(PromptRejection(error).mayHaveReachedAgent)
            }
            XCTAssertEqual(guestError.methods, ["ping"])
        }
    }

    func testPromptableAgentReturnsKindForPrefillDelivery() async throws {
        let t = ScriptedTransport { method, _ in
            XCTAssertEqual(method, "agent.list")
            return #"{"id":"x","result":{"type":"agent_list","agents":[{"pane_id":"w1:p1","agent":"agy","agent_status":"idle","name":"orch","composer":{"state":"empty"}}]}}"#
        }
        let info = try await HerdrClient(transport: t).promptableAgent(pane: "w1:p1")
        XCTAssertEqual(info?.agent, "agy")
    }
}
