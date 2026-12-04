import XCTest
import Foundation
@testable import HerdrKit

/// herdrup#276, against real shells. sshd does not exec the command the app sends:
/// it runs `<account's login shell> -c <command>`, so a fish account broke every
/// channel with exit 127 before herdr ran. This runs the exact command strings the
/// transport sends through each login shell installed here, the way sshd does, with
/// a fake `herdr` that echoes its arguments. Shells that are not installed are
/// skipped; `/bin/sh` always exists.
final class LoginShellCommandTests: XCTestCase {

    private static let candidateShells = ["sh", "bash", "dash", "zsh", "fish", "csh", "tcsh"]
    private static let binDirectories = ["/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]

    private var scratch: URL!
    private var home: URL!
    private var emptyPath: URL!
    private var herdrPath: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("herdrkit-login-shell-\(UUID().uuidString)")
        home = scratch.appendingPathComponent("home")
        emptyPath = scratch.appendingPathComponent("empty-bin")
        herdrPath = scratch.appendingPathComponent("path-bin")
        for directory in [home!, emptyPath!, herdrPath!] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    func testEveryCommandRunsHerdrUnderEveryInstalledLoginShell() throws {
        let shells = Self.installedShells()
        print("LoginShellCommandTests: running under \(shells.map(\.path))")

        let agentList = #"{"id":"1","method":"agent.list","params":{}}"#
        // Near the size limit: the whole command is one argv element to the shell.
        let large = String(repeating: #"{"text":"it's \"q\" \\ !x $(id)\n"}"#, count: 2_560)
        let largeCommand = try CitadelTransport.bridgeCommand(for: large)
        XCTAssertGreaterThan(largeCommand.utf8.count, CitadelTransport.maxCommandBytes - 2_000,
                             "the large case no longer exercises a near-limit command")
        let profileID = "0123456789abcdef0123456789abcdef"
        let cases: [(name: String, command: String, argv: [String])] = [
            ("agent.list", try CitadelTransport.bridgeCommand(for: agentList),
             ["api-bridge", CitadelTransport.encodedRequest(for: agentList)]),
            ("near-limit request", largeCommand,
             ["api-bridge", CitadelTransport.encodedRequest(for: large)]),
            ("duplex upload", CitadelTransport.herdrCommand(["api-bridge", "--duplex"]),
             ["api-bridge", "--duplex"]),
            ("machine federate", CitadelTransport.herdrCommand(["machine", "federate", profileID]),
             ["machine", "federate", profileID]),
            // #347: a named session is the global `--session` flag before the subcommand;
            // the default session sends none, so an older herdr sees the same command as before.
            ("agent.list in a named session",
             try CitadelTransport.bridgeCommand(for: agentList, session: "work.2_b-c"),
             ["--session", "work.2_b-c", "api-bridge", CitadelTransport.encodedRequest(for: agentList)]),
            ("agent.list in the default session",
             try CitadelTransport.bridgeCommand(for: agentList, session: "default"),
             ["api-bridge", CitadelTransport.encodedRequest(for: agentList)]),
            ("duplex upload in a named session",
             CitadelTransport.herdrCommand(["api-bridge", "--duplex"], session: "personal"),
             ["--session", "personal", "api-bridge", "--duplex"]),
            ("session list", CitadelTransport.herdrCommand(["session", "list", "--json"]),
             ["session", "list", "--json"]),
        ]

        // Default install location only: PATH has no herdr (non-login SSH shells lack ~/.local/bin).
        try installFakeHerdr(in: home.appendingPathComponent(".local/bin"), tag: "fallback")
        for shell in shells {
            for (name, command, argv) in cases {
                let result = try run(shell, command, path: emptyPath)
                XCTAssertEqual(result.status, 0, "\(shell.name), \(name): exit \(result.status); stderr: \(result.stderr)")
                XCTAssertEqual(result.stdout, Self.echo(tag: "fallback", argv),
                               "\(shell.name), \(name): ~/.local/bin/herdr did not receive the arguments intact")
            }
        }

        // herdr on PATH wins over the fallback.
        try installFakeHerdr(in: herdrPath, tag: "path")
        for shell in shells {
            let (name, command, argv) = cases[0]
            let result = try run(shell, command, path: herdrPath)
            XCTAssertEqual(result.status, 0, "\(shell.name), \(name): exit \(result.status); stderr: \(result.stderr)")
            XCTAssertEqual(result.stdout, Self.echo(tag: "path", argv),
                           "\(shell.name): herdr on PATH was not preferred over ~/.local/bin")
        }

        // Neither: the sentinel and exit 127, which the client classifies as not installed.
        try FileManager.default.removeItem(at: home.appendingPathComponent(".local/bin/herdr"))
        for shell in shells {
            let result = try run(shell, cases[0].command, path: emptyPath)
            XCTAssertEqual(result.status, 127, "\(shell.name): exit \(result.status); stderr: \(result.stderr)")
            XCTAssertEqual(result.stdout, "", "\(shell.name): produced stdout without herdr")
            let error = CitadelTransport.classifyBridgeFailure(
                stderr: result.stderr, exitCode: Int(result.status), host: "box.example")
            guard case TransportError.herdrNotInstalled = error else {
                XCTFail("\(shell.name): absent herdr classified as \(error)")
                continue
            }
        }
    }

    /// The board's commands, as every installed login shell runs them: the order and a note
    /// are each the bytes the app sent, in a file of their own readable by the owner alone,
    /// and read back after the board; writing or removing one leaves the others as they were.
    func testTheBoardIsReadAndItsOrderAndNotesWrittenUnderEveryInstalledLoginShell() throws {
        let files = FileManager.default
        let folder = home.appendingPathComponent(".config/herdr/board")
        let notes = folder.appendingPathComponent("fleet.notes")
        let file = folder.appendingPathComponent("fleet.order.json")
        let board = Data(#"{"generated_at":"2026-12-04T02:15:50Z","items":[]}"#.utf8)
        let line = "\n\(BoardFiles.separator)\n"
        // Larger than one payload word, with bytes a shell would mangle unquoted.
        let order = Data((#"{"order":["it's \"q\" \\ !x $(id) `id` € "#
            + String(repeating: "né ", count: 3_000) + #""]}"#).utf8)
        let note = Data(#"{"at":"2026-12-04T02:21:00Z","id":"r2:c","text":"it's \"q\" \\ !x $(id) `id` €"}"#.utf8)
        let second = Data(#"{"at":"2026-12-04T02:22:00Z","id":"r2:d","text":"another"}"#.utf8)
        let names = [BoardFiles.noteName(for: "r2:c"), BoardFiles.noteName(for: "r2:d")]
        XCTAssertGreaterThan(order.base64EncodedString().utf8.count, CitadelTransport.payloadWordBytes)
        let write = try CitadelTransport.boardOrderCommand(order)
        let writeNote = try CitadelTransport.boardNoteCommand(named: names[0], note)
        let writeSecond = try CitadelTransport.boardNoteCommand(named: names[1], second)
        let remove = try CitadelTransport.boardNoteCommand(named: names[0], nil)
        for command in [CitadelTransport.boardReadCommand, write, writeNote, remove] {
            XCTAssertTrue(CitadelTransport.isShellLiteral(String(command.dropFirst("/bin/sh -c '".count)
                .replacingOccurrences(of: "'", with: ""))), "not literal inside its quotes: \(command.prefix(200))")
        }
        // Only a hash names a note's file: nothing that could leave the folder or the quotes.
        for name in ["../x", "a", names[0].uppercased(), names[0] + "0", String(names[0].dropLast()) + "'"] {
            XCTAssertThrowsError(try CitadelTransport.boardNoteCommand(named: name, note), name)
        }
        func mode(_ url: URL) throws -> Int? { try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }

        for shell in Self.installedShells() {
            try? files.removeItem(at: home.appendingPathComponent(".config"))
            // No board on this machine: nothing is read, and nothing is started by a write.
            for command in [CitadelTransport.boardReadCommand, write, writeNote, remove] {
                XCTAssertEqual(try run(shell, command, path: emptyPath).status, 3, shell.name)
            }
            XCTAssertFalse(files.fileExists(atPath: folder.path), shell.name)

            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try board.write(to: folder.appendingPathComponent("fleet.json"))
            var read = try run(shell, CitadelTransport.boardReadCommand, path: emptyPath)
            XCTAssertEqual(read.status, 0, "\(shell.name): \(read.stderr)")
            XCTAssertEqual(read.stdout, String(decoding: board, as: UTF8.self) + line, shell.name)

            for (command, url, bytes) in [(write, file, order),
                                          (writeNote, notes.appendingPathComponent(names[0] + ".json"), note),
                                          (writeSecond, notes.appendingPathComponent(names[1] + ".json"), second)] {
                let written = try run(shell, command, path: emptyPath)
                XCTAssertEqual(written.status, 0, "\(shell.name): \(written.stderr)")
                XCTAssertEqual(try Data(contentsOf: url), bytes, "\(shell.name): \(url.lastPathComponent) is not the bytes sent")
                XCTAssertEqual(try mode(url), 0o600, shell.name)
            }
            XCTAssertEqual(try mode(notes), 0o700, shell.name)
            XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).sorted(),
                           ["fleet.json", "fleet.notes", "fleet.order.json"], "\(shell.name): a write left something behind")
            XCTAssertEqual(try files.contentsOfDirectory(atPath: notes.path).sorted(), names.map { $0 + ".json" }.sorted(), shell.name)

            read = try run(shell, CitadelTransport.boardReadCommand, path: emptyPath)
            // The board, the order, then the notes, the one written last first (or in any
            // order: both were written within the second).
            var printed = read.stdout.components(separatedBy: line)
            XCTAssertEqual(printed.count, 4, shell.name)
            XCTAssertEqual(Array(printed.prefix(2)), [board, order].map { String(decoding: $0, as: UTF8.self) }, shell.name)
            printed.removeFirst(min(2, printed.count))
            XCTAssertEqual(Set(printed), Set([note, second].map { String(decoding: $0, as: UTF8.self) }), shell.name)

            // Taking a note away leaves the other note and the order as they were. Twice is once.
            XCTAssertEqual(try run(shell, remove, path: emptyPath).status, 0, shell.name)
            XCTAssertEqual(try run(shell, remove, path: emptyPath).status, 0, shell.name)
            XCTAssertEqual(try files.contentsOfDirectory(atPath: notes.path), [names[1] + ".json"], shell.name)
            XCTAssertEqual(try Data(contentsOf: notes.appendingPathComponent(names[1] + ".json")), second, shell.name)
            XCTAssertEqual(try Data(contentsOf: file), order, shell.name)

            // A file that is there and cannot be read or removed is a failure, not "none".
            // (Root, which the Linux container runs as, can do both.)
            if getuid() != 0 {
                let kept = notes.appendingPathComponent(names[1] + ".json")
                try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: notes.path)
                let removeKept = try CitadelTransport.boardNoteCommand(named: names[1], nil)
                XCTAssertEqual(try run(shell, removeKept, path: emptyPath).status, 4, shell.name)
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: notes.path)
                XCTAssertEqual(try Data(contentsOf: kept), second, shell.name)
                try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: kept.path)
                XCTAssertEqual(try run(shell, CitadelTransport.boardReadCommand, path: emptyPath).status, 4, shell.name)
                try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: kept.path)
            }

            // What a read prints is bounded whatever the folder holds: the 64 notes written
            // last, 8 KiB of each, and only files named as notes.
            for old in 0..<70 {
                let url = notes.appendingPathComponent("old\(old).json")
                try Data("x\(old)".utf8).write(to: url)
                try files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3_600 - Double(old) * 10)], ofItemAtPath: url.path)
            }
            try Data(repeating: 0x61, count: 10_000).write(to: notes.appendingPathComponent("long.json"))
            try Data("not a note".utf8).write(to: notes.appendingPathComponent("readme.txt"))
            read = try run(shell, CitadelTransport.boardReadCommand, path: emptyPath)
            XCTAssertEqual(read.status, 0, "\(shell.name): \(read.stderr)")
            let parts = read.stdout.components(separatedBy: line)
            XCTAssertEqual(parts.count, 2 + 64, shell.name)
            XCTAssertTrue(parts.contains(String(repeating: "a", count: 8_192)), shell.name)
            XCTAssertTrue(parts.contains(String(decoding: second, as: UTF8.self)), shell.name)
            XCTAssertTrue(parts.contains("x61"), "\(shell.name): the newest 64 are 2 of now and old0...old61")
            XCTAssertFalse(parts.contains("x62"), shell.name)
            XCTAssertFalse(parts.contains("not a note"), shell.name)
        }
    }

    // MARK: - helpers

    private struct Shell { let name: String; let path: String }
    private struct Result { let status: Int32; let stdout: String; let stderr: String }

    private static func installedShells() -> [Shell] {
        candidateShells.compactMap { name in
            binDirectories.lazy
                .map { "\($0)/\(name)" }
                .first { FileManager.default.isExecutableFile(atPath: $0) }
                .map { Shell(name: name, path: $0) }
        }
    }

    /// What the fake herdr prints: its tag, then each argument on its own line.
    private static func echo(tag: String, _ argv: [String]) -> String {
        ([tag] + argv.map { "<\($0)>" }).map { $0 + "\n" }.joined()
    }

    private func installFakeHerdr(in directory: URL, tag: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let herdr = directory.appendingPathComponent("herdr")
        let script = "#!/bin/sh\necho \(tag)\nfor argument in \"$@\"; do printf '<%s>\\n' \"$argument\"; done\n"
        try script.write(to: herdr, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: herdr.path)
    }

    /// `<shell> -c <command>`, as sshd runs an exec request. Output goes to files, not
    /// pipes, so a large write on either stream cannot block the child.
    private func run(_ shell: Shell, _ command: String, path: URL) throws -> Result {
        let stdoutURL = scratch.appendingPathComponent("stdout")
        let stderrURL = scratch.appendingPathComponent("stderr")
        for url in [stdoutURL, stderrURL] {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer {
            try? stdout.close()
            try? stderr.close()
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell.path)
        process.arguments = ["-c", command]
        process.environment = ["HOME": home.path, "PATH": path.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        return Result(
            status: process.terminationStatus,
            stdout: try String(contentsOf: stdoutURL, encoding: .utf8),
            stderr: try String(contentsOf: stderrURL, encoding: .utf8))
    }
}
