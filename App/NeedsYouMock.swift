#if DEBUG
import Foundation
import HerdrKit
import notify

/// The needs-you pill's mock daemon (`HERDR_SCREENSHOT_MOCK=needsyou`, herdrup#551): a roster
/// long enough to scroll the waiting rows out of sight, on an iPad's sidebar too.
/// `HERDR_MOCK_WAITING` says how many agents are asking (default 3, may be 0); sixteen
/// working agents follow them. `HERDR_MOCK_WAITING_LATER=1` lists the asking agents only once
/// the UI test sets the state of the Darwin notification `startWaitingName` to 1: they start
/// waiting while the owner is scrolled down, when the test says so. (A delay from launch
/// raced the test's own scrolling: 20 s ran out mid-scroll in main run 49956283808.)
struct NeedsYouMockTransport: HerdrTransport {
    private let base = MockTransport()

    static let waitingNames = ["jarvis", "vetrina", "enyo-review", "phobos", "atlas"]
    static let workingNames = [
        "herdr-app", "trend-scout", "bank-qa", "huurjacht", "aste-screener", "discovery",
        "clientloop", "enyo-efm", "deimos", "fleet-tools", "gram-relay", "omp-docs",
        "mcb-sync", "vesta", "kairos", "ledger",
    ]

    static var waitingCount: Int {
        let raw = ProcessInfo.processInfo.environment["HERDR_MOCK_WAITING"].flatMap(Int.init)
        return min(max(raw ?? 3, 0), waitingNames.count)
    }

    static let startWaitingName = "inc.simcast.herdrup.mock.needs-you.start-waiting"
    private static let waitingLater = ProcessInfo.processInfo.environment["HERDR_MOCK_WAITING_LATER"] == "1"
    private static let startWaitingToken: Int32? = {
        var token: Int32 = 0
        return notify_register_check(startWaitingName, &token) == NOTIFY_STATUS_OK ? token : nil
    }()

    /// The test said to start. A failed registration or read says no, so the test fails.
    private static var startedWaiting: Bool {
        var state: UInt64 = 0
        guard let token = startWaitingToken, notify_get_state(token, &state) == NOTIFY_STATUS_OK else { return false }
        return state == 1
    }

    static var agentList: String {
        let asking = !waitingLater || startedWaiting ? waitingCount : 0
        let waiting = waitingNames.prefix(asking).enumerated().map { index, name in
            #"{"pane_id":"w1:p\#(index + 1)","name":"\#(name)","agent":"claude","agent_status":"blocked","cwd":"/root/\#(name)","terminal_title_stripped":"asking to run tests"}"#
        }
        let working = workingNames.enumerated().map { index, name in
            #"{"pane_id":"w2:p\#(index + 1)","name":"\#(name)","agent":"codex","agent_status":"working","cwd":"/root/\#(name)","terminal_title_stripped":"editing the build"}"#
        }
        let agents = (waiting + working).joined(separator: ",")
        return #"{"id":"mock","result":{"type":"agent_list","agents":[\#(agents)]}}"#
    }

    func roundTrip(_ requestLine: String) async throws -> String {
        if requestLine.contains("agent.list") { return Self.agentList }
        return try await base.roundTrip(requestLine)
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> { base.stream(requestLine) }
}
#endif
