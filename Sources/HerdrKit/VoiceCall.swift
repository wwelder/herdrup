import Foundation
import NIOCore

/// Keep API controls and the SSH attachment on the host's validate_id contract.
enum VoiceCallID {
    static func isValid(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
            switch byte {
            case 65...90, 97...122, 48...57, 95, 45: return true // A-Z a-z 0-9 _ -
            default: return false
            }
        }
    }

    static func validate(_ id: String) throws {
        guard isValid(id) else {
            throw TransportError.machineCommandFailed(stderr: "Invalid voice call ID.")
        }
    }
}

public enum VoiceCallPhase: String, Codable, Sendable {
    case starting, listening, speaking, thinking, muted, reconnecting, ended, unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }
}

/// The attach stream's S frame. A missing call gets a short terminal frame from
/// voice-attach itself, with just v, call_id, state and reason.
public struct VoiceCallState: Codable, Equatable, Sendable {
    public let v: Int
    public let callID: String
    public let paneID: String?
    public let agent: String?
    public let state: VoiceCallPhase
    public let muted: Bool?
    public let userCaption: String?
    public let agentCaption: String?
    public let elapsedMs: UInt64?
    public let micRate: Int?
    public let speakerRate: Int?
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case v, agent, state, muted, reason
        case callID = "call_id", paneID = "pane_id"
        case userCaption = "user_caption", agentCaption = "agent_caption"
        case elapsedMs = "elapsed_ms", micRate = "mic_rate", speakerRate = "speaker_rate"
    }
}

public struct VoiceCallStart: Decodable, Sendable {
    public let callID: String
    public let paneID: String
    public let agent: String
    public let port: UInt16
    public let state: VoiceCallPhase
    public let attach: [String]

    enum CodingKeys: String, CodingKey {
        case callID = "call_id", paneID = "pane_id"
        case agent, port, state, attach
    }
}

public struct VoiceCallStop: Decodable, Sendable {
    public let callID: String
    public let state: VoiceCallPhase

    enum CodingKeys: String, CodingKey {
        case callID = "call_id", state
    }
}

public struct VoiceCallStatus: Decodable, Sendable {
    public let calls: [Call]
    public let port: UInt16

    public struct Call: Decodable, Sendable {
        public let v: Int
        public let callID: String
        public let paneID: String
        public let agent: String
        public let port: UInt16
        public let pid: UInt32
        public let state: VoiceCallPhase
        public let attached: Bool
        public let muted: Bool
        public let startedUnixMs: UInt64
        public let endedUnixMs: UInt64?
        public let reason: String?

        enum CodingKeys: String, CodingKey {
            case v, agent, port, pid, state, attached, muted, reason
            case callID = "call_id", paneID = "pane_id"
            case startedUnixMs = "started_unix_ms", endedUnixMs = "ended_unix_ms"
        }
    }
}

public enum VoiceCallError: Error, Equatable, Sendable {
    case unsupported
    case notAgy
    case needsRestart
    case busy(activeCallID: String?, activePaneID: String?)
    case portInUse
    case unconfirmedHangup

    init?(_ error: APIError, response: Data) {
        switch error.code {
        case "voice_not_agy": self = .notAgy
        case "voice_needs_restart": self = .needsRestart
        case "voice_port_in_use": self = .portInUse
        case "voice_busy":
            // The usual APIError only carries code and message. The host may
            // have lost the race for the lock before either ID was available.
            struct Busy: Decodable {
                struct Detail: Decodable {
                    let active_call_id: String?
                    let active_pane_id: String?
                }
                struct Failure: Decodable { let data: Detail? }
                let error: Failure
            }
            let detail = try? JSONDecoder().decode(Busy.self, from: response).error.data
            self = .busy(activeCallID: detail?.active_call_id, activePaneID: detail?.active_pane_id)
        default: return nil
        }
    }
}

/// Both the start RPC and the attachment require an exec link with writable
/// stdin. A transport that can only issue JSON requests cannot make a call.
protocol VoiceCallTransport: HerdrTransport {
    var supportsVoiceCalls: Bool { get }
    /// One bounded API request on a new connection to the same session.
    func voiceControlRoundTrip(_ requestLine: String) async throws -> String

    /// Construct an idle channel so the client can install mute intent before the first attach.
    func voiceCallChannel(callID: String, version: String,
                          stop: @escaping @Sendable () async throws -> Void) async throws -> VoiceCallChannel
}

/// Binary frames on voice-attach, in either direction. Length excludes the five-byte header.
public struct VoiceCallFrame: Equatable, Sendable {
    public enum Kind: UInt8, Sendable {
        case mic = 0x4D, control = 0x43, audio = 0x41, state = 0x53, pong = 0x50
    }
    public enum Failure: Error, Equatable { case oversized, invalidKind, invalidMicLength }

    public let kind: Kind
    public let payload: Data
    public static let maximumLength = 1 << 20
    public static let maximumMicLength = 3_200

    public init(kind: Kind, payload: Data) throws {
        try Self.check(kind, payload.count)
        self.kind = kind
        self.payload = payload
    }

    private static func check(_ kind: Kind, _ size: Int) throws {
        guard size <= (kind == .mic ? maximumMicLength : maximumLength) else { throw Failure.oversized }
        if kind == .mic, size == 0 || !size.isMultiple(of: 2) { throw Failure.invalidMicLength }
    }

    public func encoded() -> Data {
        var data = Data([kind.rawValue])
        var count = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    public struct Decoder: Sendable {
        private var buffer = ByteBuffer()
        public init() {}

        /// One read can contain a partial header, a partial payload or many frames.
        /// Throw as soon as the header exceeds the bound. Discard the decoder on error.
        public mutating func append(_ data: Data) throws -> [VoiceCallFrame] {
            buffer.writeBytes(data)
            var frames: [VoiceCallFrame] = []
            while buffer.readableBytes >= 5 {
                let start = buffer.readerIndex
                guard let tag: UInt8 = buffer.getInteger(at: start), let kind = Kind(rawValue: tag),
                      let size: UInt32 = buffer.getInteger(at: start + 1, endianness: .little) else {
                    throw Failure.invalidKind
                }
                let count = Int(size)
                try VoiceCallFrame.check(kind, count)
                guard buffer.readableBytes >= 5 + count else { break }
                buffer.moveReaderIndex(forwardBy: 5)
                let payload = Data(buffer.readableBytesView.prefix(count))
                buffer.moveReaderIndex(forwardBy: count)
                frames.append(try VoiceCallFrame(kind: kind, payload: payload))
            }
            buffer.discardReadBytes()
            return frames
        }
    }
}
