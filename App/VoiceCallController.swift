import HerdrKit
import Observation
import SwiftUI

/// Published by the visible Gram pane. Keep the session-specific client and
/// model together: pane IDs repeat across machines and herdr sessions.
struct VoiceCallTarget: Equatable {
    let destination: String
    let client: HerdrClient
    let agent: AgentInfo
    let model: ChatModel

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.destination == rhs.destination && lhs.client === rhs.client && lhs.model === rhs.model
            && lhs.agent.paneID == rhs.agent.paneID && lhs.agent.session == rhs.agent.session
    }
}

struct VoiceCallTargetKey: PreferenceKey {
    static var defaultValue: VoiceCallTarget? { nil }
    static func reduce(value: inout VoiceCallTarget?, nextValue: () -> VoiceCallTarget?) {
        if let next = nextValue() { value = next }
    }
}

/// Shared across the compact and split layouts, including when Gram's
/// conversation is unmounted. Only an explicit End or a terminal event stops it.
@MainActor @Observable
final class VoiceCallController {
    static let shared = VoiceCallController()
    let engine = LiveVoiceEngine()
    private(set) var destination: String?
    private(set) var name = ""
    private(set) var phase: VoiceCallPhase = .ended
    private(set) var endedReason: String?
    private(set) var userCaption: String?
    private(set) var agentCaption: String?
    private(set) var began = Date.now
    private(set) var muted = false
    private(set) var activity: [TranscriptEntry] = []
    private(set) var notice: String?
    private(set) var focusRequest = 0
    var expanded = false

    var active: Bool { destination != nil }
    var displayPhase: VoiceCallPhase {
        if phase == .reconnecting || phase == .ended { return phase }
        return muted || engine.interrupted ? .muted : phase
    }

    @ObservationIgnored private var target: VoiceCallTarget?
    @ObservationIgnored private var session = UUID()
    @ObservationIgnored private var channel: VoiceCallChannel?
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var toast: Task<Void, Never>?
    @ObservationIgnored private var pendingMute: Bool?
    @ObservationIgnored private var held = false

    func start(_ target: VoiceCallTarget, name: String) {
        guard !active else { return }
        guard !SpeechDictator.micInUse else { return show("Finish dictation before starting a call.") }
        self.target = target
        self.name = name
        session = UUID()
        let token = session
        destination = target.destination
        phase = .starting
        endedReason = nil
        notice = nil
        began = .now
        expanded = true
        GramReadAloud.shared.pauseForCall()
        Task { await connect(target, token: token) }
    }

    private func connect(_ target: VoiceCallTarget, token: UUID) async {
        let allowed = await LiveVoiceEngine.permission()
        guard session == token else { return }
        guard allowed else { return finish("Enable Microphone for herdrup in Settings to make voice calls.") }

        let client = target.client
        let call: VoiceCallStart
        do {
            call = try await client.voiceCallStart(target: target.agent.paneID)
        } catch {
            guard session == token else { return }
            let message = await startError(error, client: client)
            if session == token { finish(message) }
            return
        }
        // End can win while permission, start, or the SSH open is outstanding.
        guard session == token else {
            _ = try? await client.voiceCallStop(callID: call.callID)
            return
        }

        let link: VoiceCallChannel
        do {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            link = try await client.voiceCallChannel(callID: call.callID, version: version ?? "unknown")
        } catch {
            if session == token { finish("Couldn't open the voice channel.") }
            _ = try? await client.voiceCallStop(callID: call.callID)
            return
        }
        guard session == token else {
            await link.hangup()
            return
        }
        channel = link
        engine.onHold = { [weak self] hold in self?.hold(hold) }
        engine.onFailure = { [weak self] message in self?.hangup(message: message) }
        do {
            if muted { await link.mute() }
            guard session == token else { return }
            try engine.start(channel: link)
        } catch {
            finish("Couldn't start call audio. Check the microphone and audio output.")
            await link.hangup()
            return
        }
        followTranscript(since: began)
        // Keep draining through local hangup so the host can acknowledge it.
        for await event in link.events {
            guard session == token else { continue }
            switch event {
            case .audio(let pcm): engine.play(pcm)
            case .state(let state): update(state)
            case .ended(let reason):
                finish(endMessage(reason), reason: reason)
            }
        }
    }

    private func update(_ state: VoiceCallState) {
        phase = state.state
        if let elapsed = state.elapsedMs {
            let origin = Date.now.addingTimeInterval(-Double(elapsed) / 1000)
            if abs(origin.timeIntervalSince(began)) > 0.5 { began = origin }
        }
        // A sparse reconnecting event leaves the last captions on screen.
        if state.state != .reconnecting {
            userCaption = state.userCaption
            agentCaption = state.agentCaption
            if let remote = state.muted {
                if remote == pendingMute { pendingMute = nil }
                if pendingMute == nil, !held {
                    muted = remote
                    channel?.microphone.setInputEnabled(!remote)
                }
            }
        }
        if let rate = state.speakerRate { engine.useSpeakerRate(rate) }
    }

    func toggleMute() {
        guard active, !held else { return }
        muted.toggle()
        applyMute()
    }

    private func hold(_ value: Bool) {
        guard held != value else { return }
        held = value
        if !muted { applyMute() }
    }

    private func applyMute() {
        let value = muted || held
        pendingMute = value
        guard let channel else { return }
        channel.microphone.setInputEnabled(!value)
        Task {
            if value { await channel.mute() } else { await channel.unmute() }
        }
    }

    func hangup(message: String = "Call ended") {
        guard active else { return }
        let link = channel
        finish(message, reason: "hangup")
        Task { await link?.hangup() }
    }

    private func finish(_ message: String, reason: String? = nil) {
        let old = target
        let wasConnected = channel != nil
        session = UUID()
        phase = .ended
        endedReason = reason
        poll?.cancel()
        poll = nil
        engine.stop()
        channel = nil
        target = nil
        destination = nil
        expanded = false
        activity = []
        held = false
        muted = false
        pendingMute = nil
        userCaption = nil
        agentCaption = nil
        show(message)
        // agy writes the final voice_call_context as the host closes its legs.
        if wasConnected, let old {
            Task {
                try? await Task.sleep(for: .seconds(1))
                await old.model.refresh(client: old.client)
            }
        }
    }

    func type() {
        guard active else { return }
        expanded = false
        focusRequest += 1
    }

    /// A layout change may replace the visible ChatModel mid-call. Adopt just
    /// that model, and only for the exact pane the call is attached to.
    func adopt(_ page: VoiceCallTarget?) {
        guard let page, let current = target, page.destination == current.destination,
              page.agent.paneID == current.agent.paneID, page.agent.session == current.agent.session,
              page.model !== current.model else { return }
        target = page
    }

    func polls(_ model: ChatModel) -> Bool { channel != nil && target?.model === model }

    private func followTranscript(since start: Date) {
        let threshold = UInt64(start.timeIntervalSince1970 * 1000)
        poll = Task {
            while !Task.isCancelled, let target {
                await target.model.refresh(client: target.client)
                guard !Task.isCancelled else { return }
                let latest = target.model.store.entries.reversed().lazy.filter { entry in
                    guard case .step(let step) = entry.kind else { return false }
                    return entry.tsMs >= threshold || step.status == .running
                }.prefix(8)
                let steps = Array(latest)
                if activity != steps { activity = steps }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func show(_ message: String) {
        toast?.cancel()
        notice = message
        toast = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            notice = nil
        }
    }

    private func startError(_ error: Error, client: HerdrClient) async -> String {
        switch error {
        case VoiceCallError.needsRestart:
            return "\(name)'s agy must be restarted once to enable voice."
        case VoiceCallError.busy(let id, let pane):
            let status = try? await client.voiceCallStatus(callID: id)
            let agent = status?.calls.first { $0.state != .ended && (pane == nil || pane == $0.paneID) }?.agent
            return "In a call with \(agent ?? pane ?? "another orchestrator")."
        case VoiceCallError.notAgy: return "Live calls need an agy orchestrator."
        case VoiceCallError.portInUse: return "The voice port on this machine is in use."
        case let api as APIError: return api.message
        default: return "Couldn't start a call with \(name). \(error.localizedDescription)"
        }
    }

    private func endMessage(_ reason: String?) -> String {
        switch reason {
        case "hangup", nil: return "Call ended"
        case "agy_ended": return "\(name) ended the call."
        case "connection_lost": return "Call ended. Connection lost."
        case "agy_did_not_connect": return "Call ended. \(name)'s agy didn't connect."
        case "port_in_use": return "Call ended. The voice port is in use."
        case "no_such_call": return "This call is no longer active."
        default: return "Call ended. \(reason ?? "")"
        }
    }
}
