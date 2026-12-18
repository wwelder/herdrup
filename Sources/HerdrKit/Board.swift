import Foundation

// What is left of HerdrUp's Board, whose functions moved into the Feed (#106): the owner's
// order for fleet's workstream cards, written over SSH as `~/.config/herdr/board/fleet.order.json`
// for `fleet-board-order` to read, on a herdr without `feed.order`. That file is the order and
// nothing else, replaced whole, so no write has to read what is there first.

/// The order the owner wants fleet's workstreams in, as `fleet.order.json` holds it.
public struct BoardOrder: Codable, Sendable, Equatable {
    /// The ids of the open tasks, top first, as the owner left them.
    public var order: [String]
    /// When the owner last moved a task.
    public var orderAt: Date?

    public init(order: [String] = [], orderAt: Date? = nil) {
        self.order = order
        self.orderAt = orderAt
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
    /// `fleet.order.json`: the order and when it was made, the time as ISO 8601.
    public static func encode(_ order: BoardOrder) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Keys sorted, so the same order is the same bytes.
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
