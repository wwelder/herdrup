import Crypto
import Foundation

// HerdrUp's board: the tasks a script on a machine ranks for the owner, in
// `~/.config/herdr/board/fleet.json`, and what the owner wants of them, which the app writes
// beside it for that script to read: their order as `fleet.order.json`, and a note on any as
// a file of its own in `fleet.notes/`. Each wish is one file, replaced whole, so no write
// has to read what is there first and none can undo another device's: the later order is
// the order, the later note on a task is that task's note. All of it travels over the
// owner's own SSH connection as fixed commands (`CitadelTransport.boardReadCommand`); herdr
// has no part in it.

/// One task on the board.
public struct BoardItem: Identifiable, Decodable, Sendable, Hashable {
    public enum State: String, Sendable { case moving, blocked, done }

    public let id: String
    public let rank: Int
    public let title: String
    public let state: State
    public let blockedOn: String?
    public let blockedSince: Date?
    public let next: String?
    public let eta: String?
    public let endedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, rank, title, state, next, eta
        case blockedOn = "blocked_on"
        case blockedSince = "blocked_since"
        case endedAt = "ended_at"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        rank = (try? fields.decode(Int.self, forKey: .rank)) ?? .max
        title = (try? fields.decode(String.self, forKey: .title)) ?? id
        // A state this build does not know is a task still open.
        state = (try? fields.decode(String.self, forKey: .state)).flatMap(State.init) ?? .moving
        func text(_ key: CodingKeys) -> String? {
            (try? fields.decode(String.self, forKey: key)).flatMap { $0.isEmpty ? nil : $0 }
        }
        blockedOn = text(.blockedOn)
        blockedSince = text(.blockedSince).flatMap(FeedCards.parseDate)
        next = text(.next)
        eta = text(.eta)
        endedAt = text(.endedAt).flatMap(FeedCards.parseDate)
    }

    /// How long the task has been blocked at `now`; nil for one that is not, or that does not
    /// say since when.
    public func blockedFor(at now: Date) -> TimeInterval? {
        guard state == .blocked, let blockedSince else { return nil }
        return max(0, now.timeIntervalSince(blockedSince))
    }
}

/// The board as its script published it.
public struct Board: Decodable, Sendable, Equatable {
    public let generatedAt: Date
    public let items: [BoardItem]

    enum CodingKeys: String, CodingKey {
        case items
        case generatedAt = "generated_at"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = (try? fields.decode(String.self, forKey: .generatedAt)).flatMap(FeedCards.parseDate) ?? .distantPast
        items = try fields.decode([BoardItem].self, forKey: .items)
    }

    /// The tasks still open, top first: by rank, or in the owner's order while that is newer
    /// than the board (the script has yet to publish the ranks it makes of it). A task the
    /// order does not name comes after those it does.
    public func open(order: BoardOrder) -> [BoardItem] {
        let ranked = items.filter { $0.state != .done }.enumerated()
            .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element)
        guard let at = order.orderAt, at > generatedAt else { return ranked }
        let place = Dictionary(order.order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return ranked.enumerated().sorted {
            (place[$0.element.id] ?? .max, $0.offset) < (place[$1.element.id] ?? .max, $1.offset)
        }.map(\.element)
    }

    /// The finished tasks, the latest first.
    public var done: [BoardItem] {
        items.filter { $0.state == .done }.sorted { ($0.endedAt ?? .distantPast) > ($1.endedAt ?? .distantPast) }
    }

    /// Whether the owner's order still waits for the script: newer than the board, and not
    /// the order the board already has.
    public func waits(for order: BoardOrder) -> Bool {
        open(order: order).map(\.id) != open(order: BoardOrder()).map(\.id)
    }

    /// The task blocked longest, when more than one is blocked: the one to look at first.
    public var blockedLongest: String? {
        let blocked = items.filter { $0.state == .blocked && $0.blockedSince != nil }
        guard blocked.count > 1 else { return nil }
        return blocked.min { $0.blockedSince! < $1.blockedSince! }?.id
    }
}

/// What the owner wants of the board's tasks.
public struct BoardOrder: Codable, Sendable, Equatable {
    public struct Note: Codable, Sendable, Equatable {
        public var text: String
        public var at: Date

        /// The longest note the app sends, in characters: its file stays well inside the
        /// 8 KiB of each note a read takes (`CitadelTransport.boardReadCommand`).
        public static let maxLength = 1000

        public init(text: String, at: Date) {
            self.text = text
            self.at = at
        }
    }

    /// The ids of the open tasks, top first, as the owner left them.
    public var order: [String]
    /// When the owner last moved a task.
    public var orderAt: Date?
    /// The owner's standing note on a task, by its id. Not in `fleet.order.json`: each is a
    /// file of its own (`BoardFiles.encode(note:for:)`).
    public var notes: [String: Note] = [:]

    public init(order: [String] = [], orderAt: Date? = nil, notes: [String: Note] = [:]) {
        self.order = order
        self.orderAt = orderAt
        self.notes = notes
    }

    enum CodingKeys: String, CodingKey {
        case order
        case orderAt = "order_at"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        order = (try? fields.decode([String].self, forKey: .order)) ?? []
        orderAt = try? fields.decode(Date.self, forKey: .orderAt)
    }
}

public enum BoardFiles {
    public enum Failure: Error, Equatable { case notABoard }

    /// The line `boardReadCommand` prints between files. No JSON has such a line.
    static let separator = "__HERDRUP_BOARD_ORDER__"

    /// A note as its file holds it: the task's id is inside, since the file's name is only
    /// a hash of it.
    private struct NoteFile: Codable {
        let at: Date
        let id: String
        let text: String
    }

    /// What `boardReadCommand` printed: the board, and what the owner wants of it (the order
    /// file, then every note file). Throws for a board that is not one, which a file read
    /// while its script was writing it is. An order or a note that does not read is none.
    public static func parse(_ output: Data) throws -> (board: Board, order: BoardOrder) {
        let parts = String(decoding: output, as: UTF8.self).components(separatedBy: "\n" + separator + "\n")
        guard let board = try? JSONDecoder().decode(Board.self, from: Data(parts[0].utf8)) else {
            throw Failure.notABoard
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var order = (parts.count > 1 ? try? decoder.decode(BoardOrder.self, from: Data(parts[1].utf8)) : nil) ?? BoardOrder()
        for part in parts.dropFirst(2) {
            guard let note = try? decoder.decode(NoteFile.self, from: Data(part.utf8)), !note.text.isEmpty else { continue }
            // Two files for one task (one made by hand): the later note.
            if order.notes[note.id].map({ $0.at < note.at }) ?? true {
                order.notes[note.id] = .init(text: note.text, at: note.at)
            }
        }
        return (board, order)
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Keys sorted, so the same wish is the same bytes.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// `fleet.order.json`: the order and when it was made, times as ISO 8601.
    public static func encode(_ order: BoardOrder) -> Data {
        (try? encoder().encode(order)) ?? Data("{}".utf8)
    }

    /// The file of the owner's note on the task `id`, in `fleet.notes/`.
    public static func encode(note: BoardOrder.Note, for id: String) -> Data {
        (try? encoder().encode(NoteFile(at: note.at, id: id, text: note.text))) ?? Data("{}".utf8)
    }

    /// The name of that file, without `.json`: a hash, since an id may hold anything and a
    /// file's name may not. 64 hex digits.
    public static func noteName(for id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public enum BoardTime {
    /// A stretch of time in its two largest units: "12 min", "3 h 12 min", "2 d 5 h".
    public static func span(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int(seconds)) / 60
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 48 * 60 { return "\(minutes / 60) h \(minutes % 60) min" }
        return "\(minutes / 1440) d \(minutes / 60 % 24) h"
    }
}
