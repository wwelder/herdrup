import HerdrKit
import Observation
import SwiftUI

/// Pane IDs repeat across machines and sessions. The tab's display label
/// can also differ from the actual agent name on the wire.
struct VoiceCallIdentity: Equatable {
    let destination: String
    let session: String?
    let agent: String
    let paneID: String

    func matches(agent: String?, paneID: String) -> Bool {
        self.agent == agent && self.paneID == paneID
    }
}

/// Published by the visible Gram pane, with its session-specific client.
struct VoiceCallTarget: Equatable {
    let identity: VoiceCallIdentity
    let client: HerdrClient
    let model: ChatModel
    let canStart: Bool

    /// The call is confirmed over, but agy may append voice_call_context
    /// a little later. Keep each read on this call's model and client even
    /// if the controller is already handling another call.
    @MainActor func refreshAfterCall() {
        let ended = ContinuousClock.now
        for offset in [0, 2, 6] {
            Task {
                if offset > 0 {
                    do { try await Task.sleep(until: ended + .seconds(offset), clock: .continuous) }
                    catch { return }
                }
                await model.refresh(client: client)
            }
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.client === rhs.client && lhs.model === rhs.model
            && lhs.canStart == rhs.canStart
    }
}

struct VoiceCallTargetKey: PreferenceKey {
    static var defaultValue: VoiceCallTarget? { nil }
    static func reduce(value: inout VoiceCallTarget?, nextValue: () -> VoiceCallTarget?) {
        if let next = nextValue() { value = next }
    }
}

/// Shared across the compact and split layouts and tab changes within the
/// owner home. Leaving that home permanently removes all call controls.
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
    var showingPanel: Bool { active && expanded }
    var displayPhase: VoiceCallPhase {
        if phase == .reconnecting || phase == .ended { return phase }
        return muted || engine.interrupted ? .muted : phase
    }

    // A late start can allocate a host after local End. Retain its last
    // matching page until cleanup, even if a different call is now active.
    private final class Call {
        var target: VoiceCallTarget?
        // Returning to the same page cannot revive a pending start after
        // the page went away. An established call survives tab changes.
        var lostSelection = false
        init(_ target: VoiceCallTarget) { self.target = target }
    }

    @ObservationIgnored private var session: Call?
    private var target: VoiceCallTarget? { session?.target }
    private var selected: VoiceCallIdentity?
    @ObservationIgnored private var channel: VoiceCallChannel?
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var hostStart: UInt64?
    @ObservationIgnored private var toast: Task<Void, Never>?
    @ObservationIgnored private var held = false

    func start(_ target: VoiceCallTarget, name: String) {
        guard !active, target.canStart else { return }
        guard !SpeechDictator.micInUse else { return show("Finish dictation before starting a call.") }
        let token = Call(target)
        session = token
        self.name = name
        selected = target.identity
        destination = target.identity.destination
        phase = .starting
        endedReason = nil
        notice = nil
        began = .now
        expanded = true
        GramReadAloud.shared.pauseForCall()
        Task { await connect(target, token: token) }
    }

    private func canConnect(_ token: Call, to identity: VoiceCallIdentity) -> Bool {
        session === token && !token.lostSelection && selected == identity
    }

    private func connect(_ target: VoiceCallTarget, token: Call) async {
        guard session === token else { return }
        let allowed = await LiveVoiceEngine.permission()
        guard session === token else { return }
        guard allowed else { return finish("Enable Microphone for herdrup in Settings to make voice calls.") }

        let client = target.client
        let identity = target.identity
        let changed = "The orchestrator changed. Choose it again to start a call."
        guard canConnect(token, to: identity) else { return finish(changed) }
        let call: VoiceCallStart
        let previousTimestamp: UInt64?
        do {
            // Permission can sit open indefinitely. Resolve the original name
            // and pane again on the original session before starting the host.
            let listing = try await client.agentListing()
            guard session === token else { return }
            guard canConnect(token, to: identity), listing.agents.contains(where: {
                identity.matches(agent: $0.name, paneID: $0.paneID) && $0.archived == nil &&
                    $0.machineID == nil && AgentChatSupport.isAgy($0.agent)
            }) else { return finish(changed) }
            if listing.originCapabilities?.voiceCall == false { throw VoiceCallError.unsupported }
            previousTimestamp = target.model.store.entries.lazy.map(\.tsMs).max()
            call = try await client.voiceCallStart(target: identity.paneID)
        } catch VoiceCallError.unconfirmedHangup {
            if session === token { finish(Self.unconfirmed) }
            else { show(Self.unconfirmed) }
            return
        } catch {
            guard session === token else { return }
            let message = await startError(error, client: client)
            if session === token { finish(message) }
            return
        }
        // End can win while permission, start, or the SSH open is outstanding.
        let matches = identity.matches(agent: call.agent, paneID: call.paneID)
        guard canConnect(token, to: identity), matches else {
            if session === token { finish(changed) }
            await stopUnattached(call.callID, client: client, refresh: matches ? token.target : nil)
            return
        }

        let link: VoiceCallChannel
        do {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            link = try await client.voiceCallChannel(callID: call.callID, version: version ?? "unknown",
                                                     initiallyMuted: muted)
        } catch {
            if session === token { finish("Couldn't open the voice channel.") }
            await stopUnattached(call.callID, client: client, refresh: token.target)
            return
        }
        // Last suspension before opening the mic. A disappearing Gram tab
        // invalidates this start even if its exact pane has since remounted.
        guard canConnect(token, to: identity) else {
            if session === token { finish(changed) }
            await complete(link, refresh: token.target)
            return
        }
        channel = link
        engine.onHold = { [weak self] hold in self?.hold(hold) }
        engine.onFailure = { [weak self] message in self?.hangup(message: message) }
        do {
            // A toggle can also land while awaiting the channel.
            applyMute()
            try engine.start(channel: link)
        } catch {
            finish("Couldn't start call audio. Check the microphone and audio output.")
            return
        }
        followTranscript(client: client, callID: call.callID, previousTimestamp: previousTimestamp)
        // Keep draining through local hangup so the host can acknowledge it.
        for await event in link.events {
            guard session === token else { continue }
            switch event {
            case .audio(let pcm): engine.play(pcm)
            case .state(let state): update(state)
            case .ended(let reason):
                phase = .ended
                // Don't wait for the final speaker buffer to finish playing
                // before following the host's terminal event.
                completeChannel()
                await engine.drainPlayback()
                guard session === token else { return } // local End or another call won
                finish(endMessage(reason), reason: reason)
            }
        }
    }

    private func update(_ state: VoiceCallState) {
        // A delayed host mute must never label a live local mic as off.
        phase = state.state == .muted ? .unknown : state.state
        if let elapsed = state.elapsedMs {
            let origin = Date.now.addingTimeInterval(-Double(elapsed) / 1000)
            if abs(origin.timeIntervalSince(began)) > 0.5 { began = origin }
        }
        // A sparse reconnecting event leaves the last captions on screen.
        if state.state != .reconnecting {
            userCaption = state.userCaption
            agentCaption = state.agentCaption
        }
        if let rate = state.speakerRate { engine.useSpeakerRate(rate) }
    }

    func toggleMute() {
        guard active, phase != .ended, !held else { return }
        muted.toggle()
        applyMute()
    }

    private func hold(_ value: Bool) {
        guard held != value else { return }
        held = value
        channel?.setInterruptionHold(value)
    }

    private func applyMute() {
        if muted { channel?.mute() } else { channel?.unmute() }
    }

    private static let unconfirmed = "Couldn't confirm hang-up. The call may still be active on the host."

    private func stopUnattached(_ id: String, client: HerdrClient, refresh page: VoiceCallTarget?) async {
        do { try await client.voiceCallStop(callID: id) }
        catch { return show(Self.unconfirmed) }
        page?.refreshAfterCall()
    }

    private func complete(_ link: VoiceCallChannel, refresh page: VoiceCallTarget?) async {
        guard await link.hangup() else { return show(Self.unconfirmed) }
        page?.refreshAfterCall()
    }

    /// Gram uses a FleetClients connection independent of the Agents transport.
    /// Invalidate in-flight starts and stop capture before removing the home.
    func ownerHomeDismissed() {
        session?.target = nil // Don't fetch owner content after leaving the home.
        hangup()
    }

    func hangup(message: String = "Call ended") {
        guard active else { return }
        finish(message, reason: "hangup")
    }

    private func finish(_ message: String, reason: String? = nil) {
        phase = .ended
        endedReason = reason
        engine.stop()
        completeChannel()
        session = nil
        selected = nil
        destination = nil
        expanded = false
        activity = []
        held = false
        muted = false
        userCaption = nil
        agentCaption = nil
        // A fast failed stop can finish while the final audio is draining.
        if notice != Self.unconfirmed { show(message) }
    }

    // Local teardown is immediate. End, remote EOF and protocol errors all
    // observe the same acknowledgement or fallback stop result exactly once.
    private func completeChannel() {
        guard let link = channel else { return }
        channel = nil
        poll?.cancel()
        poll = nil
        let old = target
        Task { await complete(link, refresh: old) }
    }

    func owns(_ page: VoiceCallTarget?) -> Bool {
        guard active, let page else { return false }
        return target?.identity == page.identity
    }

    var selectedTarget: VoiceCallTarget? {
        guard let target, selected == target.identity else { return nil }
        return target
    }

    func canType(on page: VoiceCallTarget?) -> Bool {
        owns(page) && selected == page?.identity
    }

    func type(on page: VoiceCallTarget?) {
        guard canType(on: page) else { return }
        expanded = false
        focusRequest += 1
    }

    /// A layout change may replace the visible ChatModel mid-call. Adopt just
    /// that model, and only for the exact pane the call is attached to.
    func adopt(_ page: VoiceCallTarget?) {
        selected = page?.identity
        if channel == nil, phase == .starting, !owns(page) { session?.lostSelection = true }
        guard let page, owns(page), page.model !== target?.model else { return }
        session?.target = page
    }

    func polls(_ model: ChatModel) -> Bool { channel != nil && target?.model === model }

    private func followTranscript(client: HerdrClient, callID: String, previousTimestamp: UInt64?) {
        let token = session
        hostStart = nil
        poll = Task {
            // Keep the one-second transcript loop independent of status RPC
            // latency. Both the status and transcript timestamps are host time.
            let clock = Task {
                while !Task.isCancelled, session === token {
                    let status = try? await client.voiceCallStatus(callID: callID)
                    guard session === token, !Task.isCancelled else { return }
                    if let start = status?.calls.first(where: { $0.callID == callID })?.startedUnixMs, start > 0 {
                        hostStart = start
                        return
                    }
                    try? await Task.sleep(for: .seconds(5))
                }
            }
            defer { clock.cancel() }
            while !Task.isCancelled, let target {
                await target.model.refresh(client: target.client)
                guard !Task.isCancelled else { return }
                let steps = Self.recentSteps(in: target.model.store.entries, started: hostStart,
                                             previousTimestamp: previousTimestamp)
                if activity != steps { activity = steps }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Until status arrives, use the last entry seen before the start RPC.
    /// With neither timestamp only steps still running are known to be live.
    static func recentSteps(in entries: [TranscriptEntry], started: UInt64?,
                            previousTimestamp: UInt64?) -> [TranscriptEntry] {
        Array(entries.reversed().lazy.filter { entry in
            guard case .step(let step) = entry.kind else { return false }
            if step.status == .running { return true }
            if let started { return entry.tsMs >= started }
            return previousTimestamp.map { entry.tsMs > $0 } ?? false
        }.prefix(8))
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
        case VoiceCallError.unsupported: return "This connection doesn't support live calls."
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
