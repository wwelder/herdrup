import AVFoundation
import HerdrKit
import SwiftUI

/// Gram's speaker: while it is on, each reply the orchestrator on screen finishes is read
/// aloud, by the saved machine that speaks (`herdrup-speak` over SSH, docs/voice.md), and
/// dictated words go out without a tap on Send. Turning it on starts loading the voice, which
/// takes minutes after a quiet half hour, so it is usually ready by the time a reply comes.
@MainActor
final class GramReadAloud: ObservableObject {
    static let shared = GramReadAloud()
    static let onKey = "gram.readAloud"
    /// `SavedHost.id.uuidString` of the machine that spoke last. It is asked first.
    static let machineKey = "speech.machine"

    /// Why the last reply was not read, until the next one is.
    @Published private(set) var note: String?
    @Published private(set) var speaking = false
    private var line: Task<Void, Never>?
    private var player: AVAudioPlayer?

    var isOn: Bool { UserDefaults.standard.bool(forKey: Self.onKey) }

    func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.onKey)
        note = nil
        if on { warm() } else { stop() }
    }

    /// Starts loading the voice on the machine that speaks.
    func warm() {
        Task {
            do {
                if try await speak(nil) == nil { note = Self.noSpeaker }
            } catch {
                note = error.localizedDescription
            }
        }
    }

    /// Reads `reply` (Markdown) after anything already queued.
    func say(_ reply: String) {
        let text = SpeakableText.from(reply)
        guard isOn, !text.isEmpty else { return }
        let before = line
        line = Task {
            await before?.value
            guard isOn, !Task.isCancelled else { return }
            speaking = true
            defer { speaking = false }
            do {
                guard let audio = try await speak(text) else { note = Self.noSpeaker; return }
                note = nil
                try await play(audio)
            } catch is CancellationError {
            } catch {
                note = "Couldn't read the reply aloud: \(error.localizedDescription)"
            }
        }
    }

    func stop() {
        line?.cancel()
        line = nil
        player?.stop()
        speaking = false
    }

    private static let noSpeaker = "None of your machines reads aloud yet. Set one up with scripts/speak-host/install.sh from the herdrup repo."

    /// Asks the machine that spoke last, then every other saved machine, and remembers the one
    /// that answers. Nil when none speaks.
    // ponytail: one after another, like VoiceTranscriber: a saved machine that is switched off
    // holds the first use up until its SSH timeout.
    private func speak(_ text: String?) async throws -> Data? {
        let last = UserDefaults.standard.string(forKey: Self.machineKey)
        let hosts = SavedHostsStore.shared.hosts
        var failure: Error?
        for host in hosts.filter({ $0.id.uuidString == last }) + hosts.filter({ $0.id.uuidString != last }) {
            try Task.checkCancellation()
            guard let client = FleetClients.shared.client(for: host) else { continue }
            do {
                guard let audio = try await client.speak(text) else { continue }
                UserDefaults.standard.set(host.id.uuidString, forKey: Self.machineKey)
                return audio
            } catch {
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
        return nil
    }

    private func play(_ audio: Data) async throws {
        #if DEBUG
        // A simulator check without sound: each reply's audio lands in this folder instead.
        if let folder = ProcessInfo.processInfo.environment["HERDR_DEBUG_SPEECH_OUT"] {
            try audio.write(to: URL(fileURLWithPath: folder).appendingPathComponent("reply-\(Int(Date().timeIntervalSince1970)).wav"))
            return
        }
        #endif
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true)
        defer { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
        let player = try AVAudioPlayer(data: audio)
        self.player = player
        player.play()
        while player.isPlaying {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
    }
}

/// The speaker switch over Gram's conversation.
struct GramReadAloudButton: View {
    @AppStorage(GramReadAloud.onKey) private var on = false
    @ObservedObject private var reader = GramReadAloud.shared

    var body: some View {
        Button {
            reader.set(!on)
        } label: {
            Image(systemName: on ? (reader.speaking ? "speaker.wave.3.fill" : "speaker.wave.2.fill") : "speaker.slash")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(on ? Palette.brand : Palette.textDim)
                .frame(width: 36, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(on ? "Stop reading replies aloud" : "Read replies aloud")
        .accessibilityIdentifier("gram-read-aloud")
    }
}
