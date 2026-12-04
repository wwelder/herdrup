import Foundation

// HerdrUp's board: the tasks a script on a machine ranks for the owner, in
// `~/.config/herdr/board/fleet.json`, and what the owner wants of them (their order, a note on
// any), which the app writes beside it as `fleet.order.json` for that script to read. Both
// travel over the owner's own SSH connection as fixed commands
// (`CitadelTransport.boardReadCommand`); herdr has no part in it.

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

/// What the owner wants of the board's tasks, as `fleet.order.json` holds it.
public struct BoardOrder: Codable, Sendable, Equatable {
    public struct Note: Codable, Sendable, Equatable {
        public var text: String
        public var at: Date

        public init(text: String, at: Date) {
            self.text = text
            self.at = at
        }
    }

    /// The ids of the open tasks, top first, as the owner left them.
    public var order: [String]
    /// When the owner last moved a task. A note leaves it alone.
    public var orderAt: Date?
    /// The owner's standing note on a task, by its id.
    public var notes: [String: Note]

    public init(order: [String] = [], orderAt: Date? = nil, notes: [String: Note] = [:]) {
        self.order = order
        self.orderAt = orderAt
        self.notes = notes
    }

    enum CodingKeys: String, CodingKey {
        case order, notes
        case orderAt = "order_at"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        order = (try? fields.decode([String].self, forKey: .order)) ?? []
        orderAt = try? fields.decode(Date.self, forKey: .orderAt)
        notes = (try? fields.decode([String: Note].self, forKey: .notes)) ?? [:]
    }
}

public enum BoardFiles {
    public enum Failure: Error, Equatable, LocalizedError {
        /// What the machine printed holds no board.
        case notABoard
        /// The order on the machine is no longer the one a write was made on.
        case changed

        public var errorDescription: String? {
            switch self {
            case .notABoard: return "The board could not be read."
            case .changed: return "The board's order kept changing on the machine while this was sent. Try again."
            }
        }
    }

    /// The line `boardReadCommand` prints between the two files. No JSON has such a line.
    static let separator = "__HERDRUP_BOARD_ORDER__"

    /// What `boardReadCommand` printed: the board, and the owner's order. Throws for a board
    /// that is not one, which a file read while its script was writing it is.
    public static func parse(_ output: Data) throws -> (board: Board, order: BoardOrder) {
        guard let board = try? JSONDecoder().decode(Board.self, from: Data(parts(output)[0].utf8)) else {
            throw Failure.notABoard
        }
        return (board, order(in: output))
    }

    /// The owner's order in what `boardReadCommand` printed, whatever state the board beside
    /// it is in. Empty when there is none yet.
    public static func order(in output: Data) -> BoardOrder {
        let parts = parts(output)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (parts.count > 1 ? try? decoder.decode(BoardOrder.self, from: Data(parts[1].utf8)) : nil) ?? BoardOrder()
    }

    /// The revision of the owner's order in what `boardReadCommand` printed: what a write
    /// hands back, so it replaces that order and no later one. nil when the machine printed
    /// none this build can hand back (digits and spaces: it goes into a command).
    public static func revision(in output: Data) -> String? {
        let parts = parts(output)
        guard parts.count > 2 else { return nil }
        let text = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
        let plain = text.utf8.allSatisfy { (48...57).contains($0) || $0 == 32 }
        return plain && !text.isEmpty && text.utf8.count <= 40 ? text : nil
    }

    private static func parts(_ output: Data) -> [String] {
        String(decoding: output, as: UTF8.self).components(separatedBy: "\n" + separator + "\n")
    }

    /// `fleet.order.json`: times as ISO 8601, keys sorted so the same wishes are the same bytes.
    public static func encode(_ order: BoardOrder) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(order)) ?? Data("{}".utf8)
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
