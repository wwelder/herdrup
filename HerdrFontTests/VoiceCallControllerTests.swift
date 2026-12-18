import XCTest
@testable import Herdr

@MainActor
final class VoiceCallControllerTests: XCTestCase {
    private func page(destination: String = "box/demo", session: String = "default",
                      agent: String = "demo", pane: String = "w1:p1") -> VoiceCallTarget {
        VoiceCallTarget(identity: VoiceCallIdentity(destination: destination, session: session,
                                                    agent: agent, paneID: pane),
                        client: .init(transport: MockTransport()), model: ChatModel(target: pane), canStart: true)
    }

    // No suspension before teardown. The queued start must check its session
    // before it requests permission, including if the next home has opened.
    func testLeavingOwnerHomeCancelsCollapsedStart() {
        let call = VoiceCallController()
        call.start(page(), name: "Demo")
        call.expanded = false
        XCTAssertTrue(call.active)
        call.ownerHomeDismissed()
        call.ownerHomeDismissed()
        XCTAssertFalse(call.active)
        XCTAssertFalse(call.expanded)
        XCTAssertEqual(call.endedReason, "hangup")
    }

    func testOnlyTheSelectedIdentityCanAdoptOrFocus() {
        let call = VoiceCallController()
        let initial = page()
        call.start(initial, name: "Display label")
        defer { call.ownerHomeDismissed() }
        XCTAssertTrue(initial.identity.matches(agent: "demo", paneID: "w1:p1"))
        XCTAssertFalse(initial.identity.matches(agent: "other", paneID: "w1:p1"))
        XCTAssertFalse(initial.identity.matches(agent: "demo", paneID: "w1:p2"))
        for other in [page(destination: "other/demo"), page(session: "work"),
                      page(agent: "other"), page(pane: "w1:p2")] {
            call.adopt(other)
            XCTAssertFalse(call.owns(other))
            call.type(on: other)
            call.type(on: initial)
            XCTAssertEqual(call.focusRequest, 0)
        }
        let remounted = page()
        call.adopt(remounted)
        XCTAssertTrue(call.owns(remounted))
        call.type(on: remounted)
        XCTAssertEqual(call.focusRequest, 1)
    }

    func testPanelAndMuteSurviveMissingOrReplacedPage() {
        let call = VoiceCallController()
        let original = page()
        call.start(original, name: "Demo")
        for target in [nil, page(destination: "elsewhere/demo"), page(pane: "w2:p1"), page(session: "work")] {
            call.expanded = false
            call.adopt(target)
            call.expanded = true
            XCTAssertTrue(call.showingPanel)
            XCTAssertFalse(call.canType(on: target))
            XCTAssertFalse(call.canType(on: original))
            call.type(on: target)
            XCTAssertTrue(call.showingPanel)
            XCTAssertEqual(call.focusRequest, 0)
            let before = call.muted
            call.toggleMute()
            XCTAssertNotEqual(call.muted, before)
        }
        call.adopt(original)
        XCTAssertTrue(call.canType(on: original))
        call.adopt(nil)
        call.hangup()
        XCTAssertFalse(call.showingPanel)
    }

    func testLeavingGramClearsTypeTargetButKeepsOwnerControls() {
        let call = VoiceCallController()
        let original = page()
        call.start(original, name: "Demo")
        XCTAssertEqual(call.selectedTarget, original)
        call.adopt(nil)
        XCTAssertNil(call.selectedTarget)
        XCTAssertTrue(call.active)
        call.expanded = false
        call.toggleMute()
        XCTAssertTrue(call.muted)
        call.expanded = true
        call.type(on: original)
        XCTAssertTrue(call.showingPanel)
        XCTAssertEqual(call.focusRequest, 0)
        call.hangup()
        XCTAssertFalse(call.active)
        XCTAssertEqual(call.notice, "Call ended")
    }

    func testVoiceIdentityFollowsHarnessChangesOnTheSamePane() throws {
        let client = page().client
        func decode<T: Decodable>(_ json: String) throws -> T {
            try JSONDecoder().decode(T.self, from: Data(json.utf8))
        }
        func match(_ harness: String) throws -> OrchestratorLookup.Match {
            let json = #"{"name":"demo","pane_id":"w1:p1","agent":\#(harness)}"#
            return try .init(client: client, agent: decode(json), capabilities: nil)
        }

        let starting = try match("null")
        let live = try match(#""agy""#)
        let replaced = try match(#""codex""#)
        XCTAssertEqual(starting.agent.paneID, live.agent.paneID)
        XCTAssertNil(starting.voiceIdentity(destination: "box/demo", named: "demo"))
        XCTAssertEqual(live.voiceIdentity(destination: "box/demo", named: "demo"),
                       VoiceCallIdentity(destination: "box/demo", session: nil, agent: "demo", paneID: "w1:p1"))
        XCTAssertNil(live.voiceIdentity(destination: "box/other", named: "other"))
        XCTAssertNil(replaced.voiceIdentity(destination: "box/demo", named: "demo"))
    }

    func testActivityUsesHostStartOrPriorTranscriptTimestamp() {
        func steps(start: UInt64?, prior: UInt64?) -> [String] {
            VoiceCallController.recentSteps(in: [
                .init(id: "old", tsMs: 9, kind: .step(.init(tool: "read", intent: "", status: .ok))),
                .init(id: "running", tsMs: 9, kind: .step(.init(tool: "read", intent: "", status: .running))),
                .init(id: "first", tsMs: 10, kind: .step(.init(tool: "read", intent: "", status: .ok))),
                .init(id: "next", tsMs: 11, kind: .step(.init(tool: "read", intent: "", status: .error)))
            ], started: start, previousTimestamp: prior).map(\.id)
        }
        XCTAssertEqual(steps(start: 10, prior: 7), ["next", "first", "running"])
        XCTAssertEqual(steps(start: nil, prior: 10), ["next", "running"])
        XCTAssertEqual(steps(start: nil, prior: nil), ["running"])
    }

    func testInspectorLeavesRoomForConversationAndEndButton() {
        XCTAssertNil(VoiceCallLayout.inspectorWidth(available: 320, regular: true))
        XCTAssertNil(VoiceCallLayout.inspectorWidth(available: 627, regular: true))
        XCTAssertNil(VoiceCallLayout.inspectorWidth(available: 800, regular: false))
        XCTAssertEqual(VoiceCallLayout.inspectorWidth(available: 628, regular: true), 260)
        XCTAssertEqual(VoiceCallLayout.inspectorWidth(available: 680, regular: true), 312)
        XCTAssertEqual(VoiceCallLayout.inspectorWidth(available: 1024, regular: true), 340)
    }
}
