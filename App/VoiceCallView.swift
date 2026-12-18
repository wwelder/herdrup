import AVKit
import HerdrKit
import SwiftUI

/// Mounted above the owner's tabs and fronted terminals in either layout.
/// Only the Type action depends on a visible, matching Gram conversation.
struct VoiceCallLayout: ViewModifier {
    let gramVisible: Bool
    let returnToGram: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var focusAfterDismiss = false
    private var call: VoiceCallController { .shared }
    private var target: VoiceCallTarget? { gramVisible ? call.selectedTarget : nil }

    /// A Mac or regular-width device can still have a 320 pt detail column.
    /// Leave 360 pt for chat and 8 pt for the inspector's trailing padding.
    static func inspectorWidth(available: CGFloat, regular: Bool) -> CGFloat? {
        let room = available - 360 - 8
        guard regular, room >= 260 else { return nil }
        return min(340, room)
    }

    func body(content: Content) -> some View {
        GeometryReader { bounds in
            let regular = ProcessInfo.processInfo.isOnMac || sizeClass == .regular
            let width = Self.inspectorWidth(available: bounds.size.width, regular: regular)
            let showSheet = call.showingPanel && width == nil
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if call.active, !call.expanded, target == nil {
                        returnBanner
                    }
                    content.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .top) {
                            if !showSheet { notice }
                        }
                }
                if let width, call.showingPanel {
                    VoiceCallPanel(inspector: true, target: target) { call.type(on: target) }
                        .frame(width: width)
                        .clipShape(RoundedRectangle(cornerRadius: 22))
                        .overlay(RoundedRectangle(cornerRadius: 22).stroke(Palette.hairline))
                        .padding([.vertical, .trailing], 8)
                        .transition(.move(edge: .trailing))
                }
            }
            .sheet(isPresented: Binding(get: { showSheet }, set: { presented in
                if !presented && showSheet { call.expanded = false }
            }), onDismiss: {
                // UIKit can only give the field focus after the sheet lets go of it.
                if focusAfterDismiss { call.type(on: target) }
                focusAfterDismiss = false
            }) {
                VoiceCallPanel(inspector: false, target: target) {
                    focusAfterDismiss = true
                    call.expanded = false
                }
                .overlay(alignment: .top) { notice }
                .presentationDetents([.fraction(0.45)])
                .presentationCornerRadius(40)
                .presentationDragIndicator(.hidden)
                .presentationBackground(Palette.surface)
            }
        }
    }

    private var returnBanner: some View {
        let off = call.muted || call.engine.interrupted
        return HStack(spacing: 4) {
            Button {
                returnToGram()
                call.expanded = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                    Text(call.phase == .starting ? "Calling \(call.name)…" : "In a call with \(call.name)")
                        .lineLimit(1)
                    Text("Return").fixedSize()
                }
                .font(Typography.app(13, .semibold))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Return to call with \(call.name)")
            .accessibilityIdentifier("gram-call-return")
            Button { call.toggleMute() } label: {
                Image(systemName: off ? "mic.slash.fill" : "mic.fill")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .disabled(call.engine.interrupted || call.phase == .ended)
            .accessibilityLabel(off ? "Unmute" : "Mute")
            .accessibilityIdentifier("gram-call-banner-mute")
            Button { call.hangup() } label: {
                Image(systemName: "phone.down.fill").foregroundStyle(Palette.died)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("End call")
            .accessibilityIdentifier("gram-call-banner-end")
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.orchestrator)
        .padding(.leading, 14).padding(.trailing, 4)
        .background(Palette.orchestrator.opacity(0.1), in: Capsule())
        .padding(.horizontal, 12).padding(.vertical, 4)
        .background(Palette.groundMachine)
    }

    @ViewBuilder private var notice: some View {
        if let message = call.notice {
            Text(verbatim: message)
                .font(Typography.app(14, .medium))
                .foregroundStyle(Palette.text)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 18))
                .shadow(color: Palette.groundMachine.opacity(0.6), radius: 10, y: 4)
                .padding(12)
                .allowsHitTesting(false)
                .accessibilityIdentifier("gram-call-notice")
        }
    }
}

private extension VoiceCallPhase {
    var label: String {
        switch self {
        case .starting: return "Starting…"
        case .listening: return "Listening"
        case .speaking: return "Speaking"
        case .thinking: return "Thinking"
        case .muted: return "Muted"
        case .reconnecting: return "Reconnecting…"
        case .ended: return "Ended"
        case .unknown: return "In call"
        }
    }

    var tint: Color {
        switch self {
        case .speaking: return Color(hex: DesignTokens.Chat.Dark.function)
        case .thinking: return Palette.working
        case .muted, .ended: return Palette.textDim
        case .reconnecting: return Palette.waiting
        default: return Palette.orchestrator
        }
    }
}

private struct VoiceCallTime: View {
    let began: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { tick in
            let seconds = max(0, Int(tick.date.timeIntervalSince(began)))
            Text(verbatim: String(format: "%02d:%02d", seconds / 60, seconds % 60))
                .font(Typography.machine(12, .medium))
                .foregroundStyle(Palette.textDim)
                .fixedSize()
        }
    }
}

private struct VoiceCallAvatar: View {
    let name: String
    var body: some View {
        Text(verbatim: String(name.prefix(1)).uppercased())
            .font(Typography.app(16, .semibold))
            .foregroundStyle(Palette.onAccent)
            .frame(width: 38, height: 38)
            .background(AgentIdentity.gradient(for: "gemini"), in: Circle())
            .accessibilityHidden(true)
    }
}

private struct VoiceCallWave: View {
    let phase: VoiceCallPhase
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let engine = VoiceCallController.shared.engine
        let meter = phase == .speaking ? engine.playback : engine.mic
        let live = phase == .speaking || phase == .listening
        let values = live && !reduceMotion ? meter.history : []
        let count = compact ? 6 : 46
        let tint = phase.tint
        Canvas { context, size in
            let step = size.width / CGFloat(count)
            let width = min(step * 0.6, 5)
            let fill = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [tint, tint.opacity(0.65)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height))
            for i in 0..<count {
                let sample = values.count - count + i
                let level = sample >= 0 ? values[sample] : 0
                let envelope = sin(.pi * (CGFloat(i) + 0.5) / CGFloat(count))
                let height = max(width, size.height * envelope * level)
                let rect = CGRect(x: (CGFloat(i) + 0.5) * step - width / 2, y: (size.height - height) / 2,
                                  width: width, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: fill)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The compact presentation sits in the composer's measured chrome. It follows
/// the keyboard and never covers the last line of the transcript.
struct VoiceCallPill: View {
    private var call: VoiceCallController { .shared }

    var body: some View {
        let phase = call.displayPhase
        HStack(spacing: 8) {
            Button {
                call.expanded = true
            } label: {
                HStack(spacing: 8) {
                    VoiceCallAvatar(name: call.name)
                    VoiceCallWave(phase: phase, compact: true).frame(width: 25, height: 17)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(verbatim: call.name).font(Typography.app(13, .semibold))
                            Text(phase.label).foregroundStyle(phase.tint)
                            VoiceCallTime(began: call.began)
                        }
                        .font(Typography.app(13, .medium))
                        Text(verbatim: summary).font(Typography.app(12)).foregroundStyle(Palette.textDim)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.up").font(.system(size: 14, weight: .semibold))
                        .frame(width: 32, height: 32).background(Palette.text.opacity(0.08), in: Circle())
                }
                .contentShape(Rectangle())
            }
            .accessibilityHint("Expand the call")
            Button { call.hangup() } label: {
                Image(systemName: "phone.down.fill")
                    .frame(width: 40, height: 40)
                    .foregroundStyle(Palette.onAccent).background(Palette.died, in: Circle())
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("End call")
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.text)
        .padding(.leading, 9).padding(.trailing, 5).padding(.vertical, 5)
        .background(Palette.surfaceRaised, in: Capsule())
        .overlay(Capsule().stroke(phase.tint.opacity(0.45)))
        .padding(.horizontal, 12)
        .accessibilityIdentifier("gram-call-pill")
    }

    private var summary: String {
        switch call.displayPhase {
        case .muted: return "Mic off"
        case .reconnecting: return "Call held on host"
        case .listening: return call.userCaption ?? "Listening…"
        default: return call.agentCaption ?? "Live voice"
        }
    }
}

private struct VoiceCallPanel: View {
    let inspector: Bool
    let target: VoiceCallTarget?
    let type: () -> Void
    private var call: VoiceCallController { .shared }
    private var phase: VoiceCallPhase { call.displayPhase }

    var body: some View {
        GeometryReader { bounds in
            let tight = bounds.size.height < 350
            VStack(spacing: 0) {
                if !inspector {
                    Button { call.expanded = false } label: {
                        Capsule().fill(Palette.text.opacity(0.3)).frame(width: 38, height: 5)
                            .frame(maxWidth: .infinity).frame(height: 22).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Collapse call")
                }
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: inspector ? 16 : 8) {
                        VoiceCallWave(phase: phase)
                            .frame(height: inspector ? 70 : (tight ? 34 : 52))
                            .padding(.horizontal, 10)
                            .padding(.vertical, inspector ? 18 : 5)
                        captions
                        if !call.activity.isEmpty { activity }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 8)
                }
                .scrollBounceBehavior(.basedOnSize)
                controls(small: inspector || tight)
            }
            .padding(.horizontal, 18)
            .padding(.top, inspector ? 18 : 0)
            .padding(.bottom, inspector ? 20 : 6)
        }
        .foregroundStyle(Palette.text)
        .buttonStyle(.plain)
        .background {
            LinearGradient(colors: [Palette.surfaceRaised, Palette.surface, inspector ? Palette.ground : Palette.surface],
                           startPoint: .top, endPoint: .bottom)
                .overlay(LinearGradient(colors: [phase.tint.opacity(0.14), .clear],
                                        startPoint: .top, endPoint: .center))
                .ignoresSafeArea()
        }
        .accessibilityIdentifier(inspector ? "gram-call-inspector" : "gram-call-sheet")
    }

    private var header: some View {
        HStack(spacing: 10) {
            VoiceCallAvatar(name: call.name)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: inspector ? "Live with \(call.name)" : call.name)
                    .font(Typography.app(16, .semibold)).lineLimit(1)
                HStack(spacing: 6) {
                    Circle().fill(phase == .reconnecting ? Palette.waiting : Palette.orchestrator)
                        .frame(width: 7, height: 7)
                    Text(phase.label).font(Typography.app(12.5, .medium)).foregroundStyle(phase.tint)
                        .lineLimit(1).minimumScaleFactor(0.75)
                    Text("·").foregroundStyle(Palette.textFaint)
                    VoiceCallTime(began: call.began)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            if !inspector {
                Label(call.engine.route, systemImage: routeIcon)
                    .font(Typography.app(12.5, .medium)).lineLimit(1)
                    .padding(.horizontal, 10).frame(maxWidth: 106, minHeight: 32)
                    .background(Palette.text.opacity(0.08), in: Capsule())
            }
            Button { call.expanded = false } label: {
                Image(systemName: inspector ? "chevron.right" : "chevron.down")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.textDim)
                    .frame(width: 32, height: 32)
                    .background(Palette.text.opacity(0.08), in: Circle())
                    .frame(height: 44)
            }
            .accessibilityLabel("Collapse call")
        }
    }

    private var routeIcon: String {
        call.engine.route.localizedCaseInsensitiveContains("airpods") ? "airpods" : "speaker.wave.2.fill"
    }

    @ViewBuilder private var captions: some View {
        if phase == .reconnecting || phase == .muted {
            let lost = phase == .reconnecting
            Label(lost ? "Reconnecting… call held on host" : (call.engine.interrupted ? "Call on hold" : "Your mic is off"),
                  systemImage: lost ? "arrow.clockwise" : "mic.slash.fill")
                .font(Typography.app(14, .medium)).foregroundStyle(phase.tint)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(phase.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
        }
        if phase == .listening {
            agentCaption
            userCaption
        } else {
            userCaption
            agentCaption
        }
    }

    private var userCaption: some View {
        VStack(alignment: .leading, spacing: 4) {
            kicker(phase == .listening ? "YOU · LIVE" : "YOU", live: phase == .listening)
            Text(verbatim: call.userCaption ?? (phase == .listening ? "Listening…" : "…"))
                .font(Typography.app(15.5))
                .foregroundStyle(phase == .listening ? Palette.text : Palette.textDim)
                .lineLimit(inspector || phase == .listening ? 3 : 1)
                .truncationMode(.head)
        }
    }

    private var agentCaption: some View {
        VStack(alignment: .leading, spacing: 4) {
            kicker(call.name.uppercased(), live: phase == .speaking)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if phase == .thinking { ProgressView().controlSize(.small).tint(Palette.working) }
                Text(verbatim: call.agentCaption ?? (phase == .thinking ? "Thinking…" : "…"))
                    .font(Typography.app(18, .medium))
                    .foregroundStyle(phase == .listening ? Palette.textDim : Palette.text)
                    .lineLimit(inspector ? 6 : (phase == .listening ? 1 : 3))
                    .truncationMode(.head)
            }
        }
    }

    private func kicker(_ label: String, live: Bool = false) -> some View {
        HStack(spacing: 5) {
            if live { Image(systemName: "waveform") }
            Text(verbatim: label).tracking(0.9)
        }
        .font(Typography.app(10.5, .semibold))
        .foregroundStyle(live ? phase.tint : Palette.textFaint)
    }

    @ViewBuilder private var activity: some View {
        if inspector {
            kicker("ACTIVITY")
            VStack(spacing: 4) { steps }
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) { steps }
            }
        }
    }

    private var steps: some View {
        ForEach(call.activity) { entry in
            if case .step(let step) = entry.kind {
                HStack(spacing: 6) {
                    if step.status == .running {
                        ProgressView().controlSize(.mini).tint(Palette.working)
                    } else {
                        Image(systemName: step.status == .error ? "xmark" : "checkmark")
                            .foregroundStyle(step.status == .error ? Palette.died : Palette.done)
                    }
                    Text(verbatim: step.intent.isEmpty ? step.tool : step.intent)
                        .font(Typography.app(12, .medium)).lineLimit(1)
                    if inspector {
                        Spacer(minLength: 2)
                        if entry.tsMs > 0 {
                            Text(Date(timeIntervalSince1970: Double(entry.tsMs) / 1000), style: .time)
                                .font(Typography.machine(10)).foregroundStyle(Palette.textDim)
                        }
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(Palette.text.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
            }
        }
    }

    private func controls(small: Bool) -> some View {
        let size: CGFloat = small ? 50 : 58
        let off = call.muted || call.engine.interrupted
        return HStack(spacing: 4) {
            Button { call.toggleMute() } label: {
                control(off ? "Unmute" : "Mute", symbol: off ? "mic.slash.fill" : "mic", size: size, selected: off)
            }
            .disabled(call.engine.interrupted)
            VStack(spacing: 6) {
                VoiceRoutePicker()
                    .frame(width: size, height: size)
                    .background(Palette.text.opacity(0.09), in: Circle())
                    .accessibilityLabel("Choose audio route")
                Text(verbatim: call.engine.route).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            Button(action: type) { control("Type", symbol: "keyboard", size: size) }
                .disabled(!call.canType(on: target))
            Button { call.hangup() } label: {
                control("End", symbol: "phone.down.fill", size: size, end: true)
            }
            .accessibilityIdentifier("gram-call-end")
        }
        .font(Typography.app(12, .medium))
        .foregroundStyle(Palette.textDim)
    }

    private func control(_ label: String, symbol: String, size: CGFloat, selected: Bool = false,
                         end: Bool = false) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: end ? 23 : 21, weight: .medium))
                .foregroundStyle(selected ? Palette.ground : Palette.text)
                .frame(width: size, height: size)
                .background(end ? Palette.died : (selected ? Palette.text : Palette.text.opacity(0.09)), in: Circle())
            Text(label).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

/// The system picker is available to UIKit on iOS and Mac Catalyst.
private struct VoiceRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView(frame: .zero)
        view.tintColor = UIColor(Palette.text)
        view.activeTintColor = UIColor(Palette.orchestrator)
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
