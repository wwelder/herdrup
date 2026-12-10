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
//
// A herdr with receipts also says where each card stands (`state`). In a source it manages,
// an answer is kept as a card of its own, `<id>/<answer>`, and stays active until the asker
// reports what it did with it (`receipt`). The app shows that and never writes it. An older
// herdr sends no `state`, and everything here then goes by the card and its reply, as before.

/// Where a card stands, as a herdr with receipts serves it.
public enum FeedState: String, Codable, Sendable {
    case unanswered
    /// Answered; the asker has not yet said what it did with the answer.
    case answeredWaiting = "answered_waiting"
    /// The same, 15 minutes or more after the answer.
    case overdue
    /// The asker could not do it. It may still report `done` later.
    case failed
    case done
    case expired
    /// Answered in a source without receipts.
    case legacyAnswered = "legacy_answered"
    case informational
    /// A state from a newer herdr: shown in the timeline, never as something to answer.
    case unknown

    public init(from decoder: Decoder) throws {
        self = FeedState(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }

    /// Answered and not yet done: shown whatever the read mark and the card's expiry.
    public var isWaitingForAsker: Bool { self == .answeredWaiting || self == .overdue || self == .failed }
}

/// The question a card asks, or the one a kept answer (`<id>/<answer>`) answered.
public struct FeedQuestion: Codable, Sendable, Hashable {
    /// The question's own id: a kept answer's card id without its `/<answer>`.
    public let id: String
    /// Which asking of that id it is. `feed.act` sends back the one the owner was shown.
    public let generation: String

    public init(id: String, generation: String) {
        self.id = id
        self.generation = generation
    }
}

/// What the asker did with the owner's answer, in its own words.
public struct FeedReceipt: Codable, Sendable, Hashable {
    public let text: String
    /// A label the asker gave itself, not a checked identity.
    public let by: String
    /// RFC 3339, as the machine sent it.
    public let at: String

    public init(text: String, by: String, at: String) {
        self.text = text
        self.by = by
        self.at = at
    }

    public var date: Date? { FeedCards.parseDate(at) }
}

/// How waking the source's `on-reply` program with an answer went. Never a receipt.
public struct FeedWake: Codable, Sendable, Hashable {
    /// `pending`, `woken` or `failed`.
    public let status: String
    /// Why the last try failed, or what the program printed.
    public let detail: String?

    public init(status: String, detail: String?) {
        self.status = status
        self.detail = detail
    }

    /// What to say under the answer: only while the answer has not been taken.
    public var note: String? { status == "woken" ? nil : detail }

    /// What the program printed as it took the answer.
    public var output: String? { status == "woken" ? detail : nil }
}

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
    /// Nil from a herdr without receipts.
    public let state: FeedState?
    public let question: FeedQuestion?
    public let receipt: FeedReceipt?
    public let wake: FeedWake?

    /// The file as a herdr without receipts lists it.
    public init(source: String, id: String, card: String?, reply: String? = nil, error: String? = nil,
                read: Bool? = nil) {
        self.init(source: source, id: id, card: card, reply: reply, error: error, read: read, state: nil)
    }

    public init(source: String, id: String, card: String?, reply: String? = nil, error: String? = nil,
                read: Bool? = nil, state: FeedState?, question: FeedQuestion? = nil,
                receipt: FeedReceipt? = nil, wake: FeedWake? = nil) {
        self.source = source
        self.id = id
        self.card = card
        self.reply = reply
        self.error = error
        self.read = read
        self.state = state
        self.question = question
        self.receipt = receipt
        self.wake = wake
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
/// One asking of a question on one machine, as its herdr names it. A source with receipts
/// asks again under the same card id (another generation), and an answer gets a card id of
/// its own (`<id>/<answer>`), so a card's id names neither. Whatever the owner does to a
/// question goes by this: the page that shows it, a reply being written, an answer on its
/// way, a star.
///
/// Its parts are kept apart and compared byte for byte. herdr takes any bytes in a source,
/// an id and a generation, so no separator is safe to join them with, and it tells apart
/// two that Swift's `String` calls equal (a composed and a decomposed é).
public struct FeedAsking: Hashable, Sendable {
    public let machine: [UInt8]?
    public let source: [UInt8]
    /// The question's id: the card's own, or for a kept answer the id it answered.
    public let question: [UInt8]
    /// Nil for a card without a `FeedQuestion`.
    public let generation: [UInt8]?

    public init(machine: String?, source: String, question: String, generation: String?) {
        self.machine = machine.map { Array($0.utf8) }
        self.source = Array(source.utf8)
        self.question = Array(question.utf8)
        self.generation = generation.map { Array($0.utf8) }
    }
}

/// What a link that names a card without its machine (a notification, a Live Activity)
/// may open (`FeedCards.match`).
public enum FeedLinkMatch: Equatable, Sendable {
    /// The one listed card the link means. Its page is that asking's, to answer like any.
    case exact(FeedEntry)
    /// Not known for certain: the card the owner may read meanwhile, if one stands out,
    /// and why. Its page takes no answer.
    case inexact(FeedEntry?, Doubt)

    public enum Doubt: Equatable, Sendable {
        /// Not every machine has listed its feed since the link was tapped.
        case unread
        /// Every machine has, and none lists the asking the link names.
        case gone
        /// More than one listed card fits.
        case several
        /// The link names no asking, and the card of that name is one of several askings.
        case unnamed
    }
}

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
    /// Where the card stands (`FeedCardFile.state`). Nil from a herdr without receipts.
    public var state: FeedState? = nil
    public var question: FeedQuestion? = nil
    public var receipt: FeedReceipt? = nil
    public var wake: FeedWake? = nil
    /// What the machine says is wrong with a card it still serves whole (`FeedCardFile.error`):
    /// why a question can't be answered. Such a card never waits for the owner.
    public var problem: String? = nil

    /// The id the card had when the feed came from one machine: what older read and starred
    /// marks, and a question push, name it by.
    public var legacyID: String { source + "/" + cardID }

    /// Whether the card asks the owner something.
    public var asks: Bool { !actions.isEmpty || input != nil }

    /// Still waiting for the owner. A herdr with receipts says so itself (`unanswered`, the
    /// cards its badge counts). For an older one: it asks, and is neither answered, settled
    /// by its script, nor expired. An answer just sent from here, or an expiry passed since
    /// the listing, ends the wait before the machine says so.
    public func isPending(at now: Date = Date()) -> Bool {
        guard reply == nil, problem == nil, !isExpired(at: now) else { return false }
        if let state { return state == .unanswered }
        return asks && outcome == nil
    }

    /// Answered, and the asker has yet to report that it is done.
    public var isWaitingForAsker: Bool { state?.isWaitingForAsker ?? false }

    /// The asking this card is of (`FeedAsking`): the same for a question and for the answer
    /// kept for it, another for the same id asked again. A card without a `question` is
    /// its own.
    public var asking: FeedAsking {
        FeedAsking(machine: machine, source: source, question: question?.id ?? cardID,
                   generation: question?.generation)
    }

    /// `source/id` of the question a kept answer answered: what the question's push and its
    /// card before the answer name it by.
    public var answeredQuestion: String? {
        guard let question, question.id != cardID else { return nil }
        return source + "/" + question.id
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
            asker: card.asker?.value, read: file.read, state: file.state, question: file.question,
            receipt: file.receipt, wake: file.wake, problem: file.error)
    }

    /// The cards named `name`, compared byte for byte: `source/id`, which carries no
    /// machine, or a card's own id. `live` are the cards of that name themselves, `kept`
    /// the answers kept for a question of that name.
    private static func named(_ name: String, in entries: [FeedEntry]) -> (live: [FeedEntry], kept: [FeedEntry]) {
        let bytes = Array(name.utf8)
        func means(_ entry: FeedEntry, _ card: String) -> Bool {
            Array(card.utf8) == bytes || entry.machine.map { Array(($0 + "|" + card).utf8) } == bytes
        }
        return (entries.filter { means($0, $0.legacyID) },
                entries.filter { entry in entry.answeredQuestion.map { means(entry, $0) } ?? false })
    }

    /// What a tapped link opens. `card` is the name it carries, `generation` the asking a
    /// herdr with receipts announced with it (`feed_generation`), `complete` whether every
    /// machine has listed its feed since the tap.
    ///
    /// A link with a generation means one asking, and the phone cannot know whose: the
    /// link names no machine. It is `exact` only when every machine has been read since
    /// the tap and exactly one listed card is that asking, as the question while it waits
    /// or as the answer kept for it. A machine that did not answer, a second card of that
    /// asking, or none (the id was asked again, or withdrawn) leave it `inexact`: a later
    /// question under the same id is never taken for the one announced.
    ///
    /// A link without a generation is from before receipts (an older herdr, a card without
    /// a generation, the app's own Live Activity). It opens the one card of that name:
    /// an older herdr's card as it always did; a card of a herdr with states only when the
    /// link names its machine too or every machine has been read, since another machine
    /// may have meant its own card of that name; and never an asking with a generation,
    /// which such a link cannot tell from the next.
    public static func match(_ card: String, generation: String?, in entries: [FeedEntry], complete: Bool) -> FeedLinkMatch {
        let (live, kept) = named(card, in: entries)
        guard let generation else {
            guard live.count <= 1 else { return .inexact(nil, .several) }
            if let entry = live.first {
                guard entry.question == nil else { return .inexact(entry, .unnamed) }
                let byMachine = Array(entry.legacyID.utf8) != Array(card.utf8)
                return entry.state == nil || byMachine || complete ? .exact(entry) : .inexact(entry, .unread)
            }
            let answers = answered(kept)
            return answers.isEmpty ? .inexact(nil, .gone) : .inexact(answers.count == 1 ? answers[0] : nil, .unnamed)
        }
        let announced = Array(generation.utf8)
        let asked = (live + kept).filter { $0.question.map { Array($0.generation.utf8) == announced } ?? false }
        switch asked.count {
        case 1: return complete ? .exact(asked[0]) : .inexact(asked[0], .unread)
        // Not listed: until every machine has been read there is no card to show for it;
        // after, the one card of that name is what its id asks now, to read.
        case 0: return complete ? .inexact(live.count == 1 ? live[0] : nil, .gone) : .inexact(nil, .unread)
        default: return .inexact(nil, .several)
        }
    }

    /// The owner's stars, as the machines serve those cards now. A star is on an asking
    /// (`FeedAsking`), not on a card id: a starred question that has been answered is served
    /// as the answer kept for it, under another id, and the star goes with it; the same id
    /// asked again is another question and does not take the star. A star keeps the whole
    /// card, so it outlives the feed dropping it; from a herdr with receipts that copy
    /// follows the card while it is served, so it ends on the last the machine said of it.
    /// A star whose asking is not served (one made before askings were told apart, too)
    /// keeps the copy it has.
    public static func stars(_ stars: [FeedEntry], servedAs entries: [FeedEntry]) -> [FeedEntry] {
        let served = Dictionary(entries.map { ($0.asking, $0) }, uniquingKeysWith: { a, _ in a })
        return stars.map { star in
            guard let now = served[star.asking], now.state != nil else { return star }
            return now
        }
    }

    /// The cards the owner answered, the latest answer first: what they can look back on.
    public static func answered(_ entries: [FeedEntry]) -> [FeedEntry] {
        entries.filter { $0.reply != nil }
            .sorted { ($0.reply?.at ?? .distantPast) > ($1.reply?.at ?? .distantPast) }
    }

    /// The answers whose asker has yet to report done, the ones that need the owner's eye on
    /// top: those the asker could not carry out, then those overdue, then the rest; among
    /// equals the longest wait first.
    public static func waitingForAsker(_ entries: [FeedEntry]) -> [FeedEntry] {
        func rank(_ entry: FeedEntry) -> Int { entry.state == .failed ? 0 : entry.state == .overdue ? 1 : 2 }
        return entries.filter(\.isWaitingForAsker).sorted { a, b in
            (rank(a), a.reply?.at ?? .distantPast) < (rank(b), b.reply?.at ?? .distantPast)
        }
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
