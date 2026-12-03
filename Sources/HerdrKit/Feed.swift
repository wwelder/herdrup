import Foundation

// HerdrUp's feed: cards scripts on the machine write to
// `~/.config/herdr/feeds/<source>/<id>.json`, served whole by `feed.list` over the owner's own
// connection (the SSH connection is the encryption, so a private summary needs no public URL).
// A card is something to read, or a question: actions to pick and/or a text field. The owner
// answers with `feed.act`; herdr records the answer beside the card (`<id>.reply.json`) and runs
// the source's `on-reply` script.
//
// What the owner has dealt with is the machine's to keep, so every device shows the same: an
// answered card is read, `feed.mark` records the rest, and `feed.list` serves both as `read`.
// herdr also keeps an answered card for 30 days after the answer, whatever its script does
// with the card: once the script has removed it, herdr serves its own copy as `<id>@<time>`.

/// One card file from `feed.list`: its JSON and the owner's answer, unparsed, or why the
/// machine could not serve it.
public struct FeedCardFile: Decodable, Sendable, Equatable {
    public let source: String
    public let id: String
    public let card: String?
    public let reply: String?
    public let error: String?
    /// Whether the owner has dealt with the card on any device, as the machine keeps it. Nil
    /// from a herdr that keeps no read marks: there the marks stay on each device.
    public let read: Bool?

    public init(source: String, id: String, card: String?, reply: String? = nil, error: String? = nil,
                read: Bool? = nil) {
        self.source = source
        self.id = id
        self.card = card
        self.reply = reply
        self.error = error
        self.read = read
    }
}

/// A button on a card. `role: "destructive"` draws it red.
public struct FeedAction: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let label: String
    public let role: String?

    public var isDestructive: Bool { role == "destructive" }
}

/// The owner's answer, as herdr recorded it.
public struct FeedReply: Codable, Sendable, Hashable {
    public let action: String?
    public let text: String?
    public let at: Date?

    public init(action: String?, text: String?, at: Date?) {
        self.action = action
        self.text = text
        self.at = at
    }
}

/// The agent that asked a card, as `herdr feed ask` stamped it: where a question about the
/// card goes. Its pane is in herdr session `session` on the machine that serves the card.
public struct FeedAsker: Codable, Sendable, Hashable {
    public let session: String
    public let paneID: String
    /// The agent's herdr name; "" when herdr had none for the pane.
    public let agent: String

    public init(session: String, paneID: String, agent: String) {
        self.session = session
        self.paneID = paneID
        self.agent = agent
    }

    enum CodingKeys: String, CodingKey {
        case session, agent
        case paneID = "pane_id"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        session = try fields.decode(String.self, forKey: .session)
        paneID = try fields.decode(String.self, forKey: .paneID)
        agent = try fields.decodeIfPresent(String.self, forKey: .agent) ?? ""
    }
}

/// One card, as the timeline and the reader show it.
public struct FeedEntry: Identifiable, Codable, Sendable, Hashable {
    /// `source/id`, the file's own name, so read and starred marks survive a rewrite. A card
    /// read from one of several machines is `machine|source/id`: two machines can serve the
    /// same file name.
    public let id: String
    public let source: String
    public let cardID: String
    public let title: String
    /// Markdown.
    public let body: String
    /// The timeline's preview; nil previews the body.
    public let summary: String?
    public let date: Date?
    public let link: URL?
    public let actions: [FeedAction]
    /// The text field's placeholder: present when the card takes text.
    public let input: String?
    /// Asked again before an action is sent.
    public let confirm: String?
    public let expires: Date?
    /// What the script made of the answer, written back into the card.
    public let outcome: String?
    public var reply: FeedReply?
    /// The machine that serves the card, as the app keys its saved machines. Nil for a card
    /// starred before the feed read every machine.
    public var machine: String? = nil
    /// The agent that asked, for a card from `herdr feed ask`. Nil for a script's card.
    public var asker: FeedAsker? = nil
    /// The machine's read mark (`FeedCardFile.read`). Nil when the machine keeps none.
    public var read: Bool? = nil

    /// The id the card had when the feed came from one machine: what older read and starred
    /// marks, and a question push, name it by.
    public var legacyID: String { source + "/" + cardID }

    /// Whether the card asks the owner something.
    public var asks: Bool { !actions.isEmpty || input != nil }

    /// Still waiting for the owner: it asks, and is neither answered, settled by its script,
    /// nor expired.
    public func isPending(at now: Date = Date()) -> Bool {
        asks && reply == nil && outcome == nil && !isExpired(at: now)
    }

    public func isExpired(at now: Date = Date()) -> Bool { expires.map { $0 <= now } ?? false }

    /// The answer in a few words: the chosen action's label, then the text.
    public var replySummary: String? {
        guard let reply else { return nil }
        let label = reply.action.map { id in actions.first { $0.id == id }?.label ?? id }
        let parts = [label, reply.text.map { "“\($0)”" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

public enum FeedCards {
    public enum Failure: Error, Equatable { case notACard }

    /// The card in `file`; throws when its JSON is not an object.
    public static func entry(_ file: FeedCardFile, machine: String? = nil) throws -> FeedEntry {
        guard let json = file.card,
              let card = try? JSONDecoder().decode(Card.self, from: Data(json.utf8)) else {
            throw Failure.notACard
        }
        let reply = file.reply
            .flatMap { try? JSONDecoder().decode(Reply.self, from: Data($0.utf8)) }
            .map { FeedReply(action: $0.action, text: $0.text, at: $0.at.flatMap(parseDate)) }
        let body = card.body ?? ""
        let title = card.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = file.source + "/" + file.id
        return FeedEntry(
            id: machine.map { $0 + "|" + name } ?? name, source: file.source, cardID: file.id,
            title: title.isEmpty ? file.id : title, body: body,
            summary: card.summary?.isEmpty == false ? card.summary : nil,
            date: card.date.flatMap(parseDate), link: card.link.flatMap { URL(string: $0) },
            actions: card.actions ?? [], input: card.input, confirm: card.confirm,
            expires: card.expires.flatMap(parseDate), outcome: card.outcome, reply: reply, machine: machine,
            asker: card.asker?.value, read: file.read)
    }

    /// The cards the owner answered, the latest answer first: what they can look back on.
    public static func answered(_ entries: [FeedEntry]) -> [FeedEntry] {
        entries.filter { $0.reply != nil }
            .sorted { ($0.reply?.at ?? .distantPast) > ($1.reply?.at ?? .distantPast) }
    }

    /// Where the owner goes once they have answered `id`, one of the `waiting` cards in the
    /// order "Needs you" lists them: the card after it, or the first when it was the last.
    /// Nil when no other card waits.
    public static func next(after id: String, in waiting: [FeedEntry]) -> FeedEntry? {
        let rest = waiting.filter { $0.id != id }
        guard !rest.isEmpty else { return nil }
        return rest[(waiting.firstIndex { $0.id == id } ?? 0) % rest.count]
    }

    /// Newest first; undated cards last, in their given order.
    public static func newestFirst(_ entries: [FeedEntry]) -> [FeedEntry] {
        entries.enumerated().sorted { a, b in
            switch (a.element.date, b.element.date) {
            case let (x?, y?): return x != y ? x > y : a.offset < b.offset
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// ISO 8601, with or without fractional seconds.
    static func parseDate(_ text: String) -> Date? {
        for formatter in isoFormatters { if let date = formatter.date(from: text) { return date } }
        return nil
    }

    private static let isoFormatters: [ISO8601DateFormatter] = {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions.insert(.withFractionalSeconds)
        return [plain, fractional]
    }()

    private struct Card: Decodable {
        let title: String?
        let body: String?
        let summary: String?
        let date: String?
        let link: String?
        let actions: [FeedAction]?
        let input: String?
        let confirm: String?
        let expires: String?
        let outcome: String?
        let asker: Lenient<FeedAsker>?
    }

    /// A field read when it is well formed and dropped when it is not, so that a card with
    /// an odd `asker` still shows.
    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) { value = try? Value(from: decoder) }
    }

    private struct Reply: Decodable {
        let action: String?
        let text: String?
        let at: String?
    }
}

/// The read marks of one device, brought in line with a machine that keeps them (`feed.mark`).
public enum FeedMarks {
    /// What the device's marks become after `machine` listed `cards`, and which of them the
    /// machine has yet to confirm (`unsent`: card id to read or not).
    ///
    /// The machine's word is final, with two exceptions. A change made here that it has not
    /// confirmed (`unsent`) stands, and stays queued until the request that carries it is
    /// acknowledged: a listing that happens to agree does not settle it, because an earlier,
    /// opposite request may still be on its way. And the first time a machine with marks is
    /// met (`firstMeeting`), what this device had read is sent up rather than dropped, so a
    /// card read on either device ends up read on both.
    /// Cards without a mark from the machine (an older herdr) are left as they are, and a
    /// queued change for a card the machine no longer lists is dropped.
    public static func settle(read: Set<String>, unsent: [String: Bool], cards: [FeedEntry],
                              firstMeeting: Bool) -> (read: Set<String>, unsent: [String: Bool]) {
        var read = read
        var queued: [String: Bool] = [:]
        for card in cards {
            guard let served = card.read else { continue }
            if let wanted = unsent[card.id] {
                if wanted { read.insert(card.id) } else { read.remove(card.id) }
                queued[card.id] = wanted
            } else if served {
                read.insert(card.id)
            } else if firstMeeting, read.contains(card.id) {
                queued[card.id] = true
            } else {
                read.remove(card.id)
            }
        }
        return (read, queued)
    }

    /// The cards among `cards` that a read mark from before the feed had several machines
    /// (`FeedEntry.legacyID`, a bare `source/id`) carries over to.
    public static func legacy(read: Set<String>, cards: [FeedEntry]) -> [String] {
        cards.filter { $0.machine != nil && !read.contains($0.id) && read.contains($0.legacyID) }.map(\.id)
    }
}
