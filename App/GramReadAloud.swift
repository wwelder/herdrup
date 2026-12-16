import AVFoundation
import HerdrKit
import SwiftUI

/// Gram's speaker: while it is on, each reply the orchestrator on screen finishes is read
/// aloud, by the saved machine that speaks (`herdrup-speak` over SSH, docs/voice.md), and
/// a dictation the owner stops is sent. Turning it on starts loading the voice, which takes
/// minutes after a quiet half hour, so it is usually ready by the time a reply comes.
@MainActor
final class GramReadAloud: ObservableObject {
    static let shared = GramReadAloud()
    static let onKey = "gram.readAloud"
    /// `SavedHost.id.uuidString` of the machine that spoke last. It is asked first.
    static let machineKey = "speech.machine"

    /// Why the last reply was not read, until the next one is.
    @Published private(set) var note: String?
    @Published private(set) var speaking = false
    /// A composer is recording: a reply waits for it, and playing stops so the mic has the
    /// audio session to itself.
    var micBusy = false {
        didSet { if micBusy { player?.stop() } }
    }
    /// Bumped by `stop` and by another conversation: work from before ends at its next step.
    private var generation = 0
    private var conversation: String?
    /// The replies queued, oldest first; each waits for the one before.
    private var queue: [Task<Void, Never>] = []
    private var player: AVAudioPlayer?

    var isOn: Bool { UserDefaults.standard.bool(forKey: Self.onKey) }

    func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.onKey)
        note = nil
        if on { warm() } else { stop() }
    }

    /// The page for `conversation` reads replies from now on; another one's stop.
    func listen(to conversation: String) {
        if conversation != self.conversation { stop() }
        self.conversation = conversation
    }

    /// Reads `reply` (Markdown) after anything already queued for the same conversation.
    func say(_ reply: String, for conversation: String) {
        let text = SpeakableText.from(reply)
        guard isOn, conversation == self.conversation, !text.isEmpty else { return }
        let generation = self.generation
        let before = queue.last
        queue.append(Task {
            await before?.value
            defer { if self.generation == generation { self.queue.removeFirst() } }
            guard self.generation == generation, isOn else { return }
            speaking = true
            defer { if self.generation == generation { speaking = false } }
            do {
                let audio = try await speak(text)
                guard self.generation == generation else { return }
                guard let audio else { note = Self.noSpeaker; return }
                note = nil
                while micBusy {
                    try await Task.sleep(nanoseconds: 300_000_000)
                }
                guard self.generation == generation else { return }
                try await play(audio)
            } catch is CancellationError {
            } catch {
                if self.generation == generation {
                    note = "Couldn't read the reply aloud: \(error.localizedDescription)"
                }
            }
        })
    }

    func stop() {
        generation += 1
        queue.forEach { $0.cancel() }
        queue = []
        player?.stop()
        speaking = false
    }

    /// Starts loading the voice on the machine that speaks.
    private func warm() {
        let generation = self.generation
        Task {
            let found: Result<HerdrClient?, Error>
            do { found = .success(try await speaker()) } catch { found = .failure(error) }
            guard self.generation == generation, isOn else { return }
            switch found {
            case .success(nil): note = Self.noSpeaker
            case .failure(let error): note = error.localizedDescription
            case .success: break
            }
        }
    }

    private static let noSpeaker = "None of your machines reads aloud yet. Set one up with scripts/speak-host/install.sh from the herdrup repo."

    /// `text` as WAV from the machine that speaks, nil when none does. The text goes only to
    /// a machine that has just answered as a speaker.
    private func speak(_ text: String) async throws -> Data? {
        guard let client = try await speaker() else { return nil }
        return try await client.speak(text)
    }

    /// The saved machine that speaks, found with `herdrup-speak --warm`, which carries no
    /// text and starts loading the voice: the one that spoke last first, then every other.
    // ponytail: one after another, like VoiceTranscriber: a saved machine that is switched off
    // holds the first use up until its SSH timeout.
    private func speaker() async throws -> HerdrClient? {
        let last = UserDefaults.standard.string(forKey: Self.machineKey)
        let hosts = SavedHostsStore.shared.hosts
        var failure: Error?
        for host in hosts.filter({ $0.id.uuidString == last }) + hosts.filter({ $0.id.uuidString != last }) {
            try Task.checkCancellation()
            guard let client = FleetClients.shared.client(for: host) else { continue }
            do {
                guard try await client.speak(nil) != nil else { continue }
                UserDefaults.standard.set(host.id.uuidString, forKey: Self.machineKey)
                return client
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
        // The mic may have taken the session meanwhile; it is then the mic's to end.
        defer { if !micBusy { try? session.setActive(false, options: .notifyOthersOnDeactivation) } }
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
