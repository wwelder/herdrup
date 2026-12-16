import XCTest
import Foundation
import Citadel
import NIOCore
@testable import HerdrKit

/// The agent-voice command under /bin/sh with fake herdr, pactl and pacat: it holds Space
/// in the pane while the audio plays, stops typing once the audio ends, and backs out with
/// exit 5 (deleting its Spaces) when Claude Code is not listening.
final class AgentVoiceCommandTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("herdrkit-voice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("bin"),
                                                withIntermediateDirectories: true)
        try fake("herdr", #"echo "$*" >> "$HOME/herdr.log"; case "$*" in *"pane read"*) [ -e "$HOME/listening" ] && echo "listening…";; esac; exit 0"#)
        try fake("pactl", #"echo "$*" >> "$HOME/pactl.log""#)
        try fake("pacat", #"cat > "$HOME/pcm""#)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    func testCommandIsLiteralForLoginShellsAndRefusesPanesItCannotName() {
        XCTAssertTrue(CitadelTransport.isShellLiteral(CitadelTransport.agentVoiceScript))
        XCTAssertTrue(CitadelTransport.isShellLiteral(CitadelTransport.agentVoiceSettleScript))
        XCTAssertNil(CitadelTransport.agentVoiceCommand(pane: "studio/w1:p4", session: nil))
        XCTAssertNil(CitadelTransport.agentVoiceCommand(pane: "w1:p1'", session: nil))
    }

    func testHoldsSpaceWhileTheAudioPlaysAndStopsAfter() throws {
        FileManager.default.createFile(atPath: home.appendingPathComponent("listening").path, contents: nil)
        let audio = Data(repeating: 7, count: 32_000)
        let (status, stderr) = try run(pane: "w1:p1", session: "work", audio: audio)
        XCTAssertEqual(status, 0, stderr)
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("pcm")), audio)
        XCTAssertTrue(try log("pactl").contains { $0.hasPrefix("load-module module-null-sink") })
        XCTAssertTrue(try log("pactl").contains("set-default-source herdrup_mic"))
        Thread.sleep(forTimeInterval: 0.2)
        let spaces = try log("herdr").filter { $0 == "--session work pane send-keys w1:p1 space" }.count
        XCTAssertGreaterThanOrEqual(spaces, 8)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(try log("herdr").filter { $0.hasSuffix(" space") }.count, spaces,
                       "Space kept coming after the audio ended")
    }

    func testBacksOutWhenClaudeIsNotListening() throws {
        let (status, stderr) = try run(pane: "w1:p1", session: nil, audio: Data(count: 3_200))
        XCTAssertEqual(status, 5)
        XCTAssertTrue(stderr.contains("/voice"), stderr)
        XCTAssertTrue(try log("herdr").contains { $0.hasPrefix("pane send-keys w1:p1 backspace") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("pcm").path))
    }

    func testSettleWaitsOutListeningAndTheLastWords() throws {
        // Reads 1-2 still listen; read 3 brings the last word; then the prompt holds still.
        try fake("herdr", #"n=$(($(cat "$HOME/reads" 2>/dev/null || echo 0)+1)); echo $n > "$HOME/reads"; echo "✽ Working $n"; [ $n -le 2 ] && echo "listening…"; echo "──────────"; if [ $n -le 2 ]; then echo "❯ say hi"; else echo "❯ say hi please"; fi; echo "──────────"; echo "-- INSERT --""#)
        let (status, stderr) = try run(pane: "w1:p1", session: nil, audio: Data(),
                                       script: CitadelTransport.agentVoiceSettleScript)
        XCTAssertEqual(status, 0, stderr)
        // A changing line outside the prompt box (Claude's spinner) does not hold it up.
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent("reads"), encoding: .utf8), "6\n")
    }

    func testTranscribeHandsOverExactlyTheCountedAudioAndPrintsTheWords() throws {
        XCTAssertTrue(CitadelTransport.isShellLiteral(
            String(CitadelTransport.transcribeCommand.dropFirst("/bin/sh -c '".count).dropLast())))
        // The fake takes the count it is told and reports how much of it arrived; stdin
        // stays open past the audio, as the app's exec channel does, so only the count
        // can end it.
        try fake("herdrup-transcribe", #"printf "heard %s bytes of %s\n" "$(head -c "$1" | wc -c | tr -d " ")" "$1""#)
        let (status, stdout) = try transcribe(stdin: Data("32000\n".utf8) + Data(repeating: 7, count: 32_000) + Data("left over".utf8))
        XCTAssertEqual(status, 0)
        XCTAssertEqual(stdout, "heard 32000 bytes of 32000\n")
    }

    func testTranscribeExits127OnAMachineThatIsNotAVoiceHost() throws {
        XCTAssertEqual(try transcribe(stdin: Data("4\nabcd".utf8)).0, 127)
    }

    private func transcribe(stdin: Data) throws -> (Int32, String) {
        let input = home.appendingPathComponent("stdin")
        try stdin.write(to: input)
        let process = Process()
        let out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", CitadelTransport.transcribeCommand]
        // HOME's .local/bin is where the command looks besides PATH; the fakes live in bin.
        process.environment = ["HOME": home.path, "PATH": home.appendingPathComponent("bin").path + ":/usr/bin:/bin"]
        process.standardInput = try FileHandle(forReadingFrom: input)
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let stdout = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, stdout)
    }

    // MARK: - helpers

    private func fake(_ name: String, _ body: String) throws {
        let url = home.appendingPathComponent("bin/\(name)")
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func log(_ name: String) throws -> [String] {
        try String(contentsOf: home.appendingPathComponent("\(name).log"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
    }

    /// `/bin/sh -c <command>`, as sshd runs the exec request, with `audio` as stdin.
    private func run(pane: String, session: String?, audio: Data,
                     script: String = CitadelTransport.agentVoiceScript) throws -> (Int32, String) {
        let command = try XCTUnwrap(CitadelTransport.agentVoiceCommand(pane: pane, session: session, script: script))
        let input = home.appendingPathComponent("stdin")
        try audio.write(to: input)
        let errors = home.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["HOME": home.path, "PATH": home.appendingPathComponent("bin").path + ":/usr/bin:/bin"]
        process.standardInput = try FileHandle(forReadingFrom: input)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: errors)
        try process.run()
        process.waitUntilExit()
        return (process.terminationStatus, try String(contentsOf: errors, encoding: .utf8))
    }
}

/// `CitadelTransport.transcribe(pcm:over:limit:)` without SSH: the words come back, and a
/// machine that never answers is given up on at the deadline or at a cancel, its channel's
/// run ended before the call returns.
final class TranscribeAttemptTests: XCTestCase {
    /// Answers `words`, or (nil) never answers until its task is cancelled, which is how a
    /// connection of its own ends on a close.
    struct Link: RequestChannelLink {
        let words: String?
        let ended = Flag()
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            var isSet: Bool { lock.withLock { value } }
        }
        func run(
            stdin: AsyncStream<ByteBuffer>,
            onOutput: @escaping @Sendable (ExecCommandOutput) async -> Void
        ) async throws {
            defer { ended.set() }
            guard let words else { return try await Task.sleep(for: .seconds(60)) }
            await onOutput(.stdout(ByteBuffer(string: words + "\n")))
        }
    }

    func testTheWordsComeBack() async throws {
        let text = try await CitadelTransport.transcribe(
            pcm: Data(count: 64), over: Link(words: " voice test "), limit: .seconds(5))
        XCTAssertEqual(text, "voice test")
    }

    func testAMachineThatNeverAnswersIsGivenUpOnAtTheDeadline() async {
        let link = Link(words: nil)
        do {
            _ = try await CitadelTransport.transcribe(pcm: Data(count: 64), over: link, limit: .milliseconds(50))
            XCTFail("no deadline")
        } catch {
            XCTAssertTrue(error is DeadlineExceeded, "\(error)")
        }
        XCTAssertTrue(link.ended.isSet, "the attempt's channel outlived the deadline")
    }

    func testACancelEndsTheAttemptAndItsChannel() async {
        let link = Link(words: nil)
        let attempt = Task {
            try await CitadelTransport.transcribe(pcm: Data(count: 64), over: link, limit: .seconds(60))
        }
        try? await Task.sleep(for: .milliseconds(50))
        attempt.cancel()
        let result = await attempt.result
        XCTAssertThrowsError(try result.get())
        XCTAssertTrue(link.ended.isSet, "the attempt's channel outlived the cancel")
    }
}

/// `CitadelTransport.speak(probe:over:limit:)` without SSH: only an "ok" makes a machine a
/// speaker, and a cancel is never an answer, even from a channel that ends quietly on it.
final class SpeakAttemptTests: XCTestCase {
    struct Link: RequestChannelLink {
        let answer: String?
        func run(
            stdin: AsyncStream<ByteBuffer>,
            onOutput: @escaping @Sendable (ExecCommandOutput) async -> Void
        ) async throws {
            // nil: waits, and on a cancel returns as if the command had ended.
            guard let answer else { try? await Task.sleep(for: .seconds(60)); return }
            await onOutput(.stdout(ByteBuffer(string: answer)))
        }
    }

    func testOnlyAnOkMakesASpeaker() async throws {
        let ok = try await CitadelTransport.speak(probe: true, over: Link(answer: "ok loading\n"), limit: .seconds(5))
        XCTAssertNotNil(ok)
        do {
            _ = try await CitadelTransport.speak(probe: true, over: Link(answer: ""), limit: .seconds(5))
            XCTFail("an empty answer made a speaker")
        } catch {}
        let audio = try await CitadelTransport.speak(probe: false, over: Link(answer: "RIFF"), limit: .seconds(5))
        XCTAssertEqual(audio, Data("RIFF".utf8))
    }

    /// Sends more than the speech cap, then waits until the caller closes its input.
    struct Flood: RequestChannelLink {
        func run(
            stdin: AsyncStream<ByteBuffer>,
            onOutput: @escaping @Sendable (ExecCommandOutput) async -> Void
        ) async throws {
            let chunk = ByteBuffer(bytes: [UInt8](repeating: 0, count: 1 << 20))
            for _ in 0..<40 { await onOutput(.stdout(chunk)) }
            for await _ in stdin {}
        }
    }

    func testSpeechLargerThanTheCapClosesTheChannelAndFails() async {
        do {
            _ = try await CitadelTransport.speak(probe: false, over: Flood(), limit: .seconds(5))
            XCTFail("an answer past the cap was taken")
        } catch {
            XCTAssertFalse(error is DeadlineExceeded, "the channel was not closed: \(error)")
            XCTAssertTrue("\(error)".contains("larger than"), "\(error)")
        }
    }

    func testACancelIsNeverAnAnswer() async {
        let attempt = Task { try await CitadelTransport.speak(probe: true, over: Link(answer: nil), limit: .seconds(60)) }
        try? await Task.sleep(for: .milliseconds(50))
        attempt.cancel()
        let result = await attempt.result
        XCTAssertThrowsError(try result.get())
    }

    func testAMachineThatNeverAnswersIsGivenUpOn() async {
        do {
            _ = try await CitadelTransport.speak(probe: false, over: Link(answer: nil), limit: .milliseconds(50))
            XCTFail("no deadline")
        } catch {
            XCTAssertTrue(error is DeadlineExceeded, "\(error)")
        }
    }
}
