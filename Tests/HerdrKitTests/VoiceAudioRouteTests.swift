import XCTest
@testable import HerdrKit

final class VoiceAudioRouteTests: XCTestCase {
    private typealias Route = VoiceAudioRoute<Int>
    private let running = Route(input: 48, output: 48, inputs: ["mic"], outputs: ["speaker"])

    func testNotificationsAloneNeverRebuild() {
        for reason in Route.Reason.allCases {
            XCTAssertFalse(Route.shouldRebuild(reason: reason, engineRunning: true, previous: running,
                                               current: running, ownConfiguration: false))
        }
    }

    func testOnlyDeviceSwitchesActOnPortChangeAlone() {
        for current in [Route(input: 48, output: 48, inputs: ["usb"], outputs: ["speaker"]),
                        Route(input: 48, output: 48, inputs: ["mic"], outputs: ["headset"])] {
            for reason in Route.Reason.allCases {
                let device: [Route.Reason] = [.newDeviceAvailable, .oldDeviceUnavailable, .override,
                                              .noSuitableRouteForCategory]
                XCTAssertEqual(Route.shouldRebuild(reason: reason, engineRunning: true, previous: running,
                                                   current: current, ownConfiguration: false), device.contains(reason))
                XCTAssertFalse(Route.shouldRebuild(reason: reason, engineRunning: true, previous: running,
                                                   current: current, ownConfiguration: true))
            }
        }
    }

    func testStoppedEngineOrEitherFormatChangeRequiresRecoveryOutsideConfiguration() {
        for reason in Route.Reason.allCases {
            for own in [true, false] {
                XCTAssertEqual(Route.shouldRebuild(reason: reason, engineRunning: false, previous: running,
                                                   current: nil, ownConfiguration: own), !own)
                for current in [Route(input: 16, output: 48, inputs: ["mic"], outputs: ["speaker"]),
                                Route(input: 48, output: 24, inputs: ["mic"], outputs: ["speaker"])] {
                    XCTAssertEqual(Route.shouldRebuild(reason: reason, engineRunning: true, previous: running,
                                                       current: current, ownConfiguration: own), !own)
                }
            }
        }
    }
}
