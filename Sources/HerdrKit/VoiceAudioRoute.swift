/// The hardware formats and active ports, captured after the graph starts.
/// The app uses AVAudioFormat's functional equality for each direction.
public struct VoiceAudioRoute<Format: Equatable>: Equatable {
    public enum Reason: CaseIterable {
        case newDeviceAvailable, oldDeviceUnavailable, override, noSuitableRouteForCategory
        case routeConfigurationChange, categoryChange, wakeFromSleep, unknown

        public var deviceSwitch: Bool {
            switch self {
            case .newDeviceAvailable, .oldDeviceUnavailable, .override, .noSuitableRouteForCategory: return true
            case .routeConfigurationChange, .categoryChange, .wakeFromSleep, .unknown: return false
            }
        }
    }

    private let input: Format
    private let output: Format
    private let inputs: Set<String>
    private let outputs: Set<String>

    public init(input: Format, output: Format, inputs: [String], outputs: [String]) {
        self.input = input
        self.output = output
        self.inputs = Set(inputs)
        self.outputs = Set(outputs)
    }

    /// Session activation and voice processing can post their own route
    /// notifications. The reason alone is never enough to drop a live tap.
    public static func shouldRebuild(reason: Reason, engineRunning: Bool, previous: Self?,
                                     current: Self?, ownConfiguration: Bool) -> Bool {
        guard !ownConfiguration else { return false }
        guard engineRunning else { return true }
        guard let previous, let current else { return false }
        if previous.input != current.input || previous.output != current.output { return true }
        return reason.deviceSwitch && (previous.inputs != current.inputs || previous.outputs != current.outputs)
    }
}
