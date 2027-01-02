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
    /// The images herdr holds for the card's question (`feed.ask_images`), as `feed.list`
    /// gives them, each read when well formed. A card's own `images` field is publisher data
    /// and is never read: a herdr that does not list them shows none.
    public var heldImages: [FeedImage] { images?.images ?? [] }
    fileprivate let images: HeldImages?
    /// The card's own `history` as its herdr serves it (`FeedCardInfo.history`), each
    /// well-formed step kept and the rest dropped. Nil from a herdr that predates it.
    public var steps: [FeedStep]? { history?.items }
    fileprivate let history: LenientList<FeedStep>?
    /// The SHA-256 of `card` (`FeedCardInfo.revision`): which version of the card this is,
    /// so an answer goes only to the card shown (`feed.act_shown`). Nil from an older herdr.
    public let revision: String?

    /// The file as a herdr without receipts lists it.
    public init(source: String, id: String, card: String?, reply: String? = nil, error: String? = nil,
                read: Bool? = nil) {
        self.init(source: source, id: id, card: card, reply: reply, error: error, read: read, state: nil)
    }

    public init(source: String, id: String, card: String?, reply: String? = nil, error: String? = nil,
                read: Bool? = nil, state: FeedState?, question: FeedQuestion? = nil,
                receipt: FeedReceipt? = nil, wake: FeedWake? = nil, images: [FeedImage]? = nil,
                steps: [FeedStep]? = nil, revision: String? = nil) {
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
        self.images = images.map(HeldImages.init)
        self.history = steps.map(LenientList.init)
        self.revision = revision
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
    /// The answer's token: what `feed.image` takes as `token` for the answer's images.
    public var answer: String? = nil
    /// The images the owner answered with, on a herdr that keeps them.
    public var images: [FeedImage]? = nil

    public init(action: String?, text: String?, at: Date?, answer: String? = nil, images: [FeedImage]? = nil) {
        self.action = action
        self.text = text
        self.at = at
        self.answer = answer
        self.images = images.flatMap { $0.isEmpty ? nil : $0 }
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

/// What a tapped notification opens (`FeedCards.match`).
public enum FeedLinkMatch: Equatable, Sendable {
    /// The one listed card that fits: it opens as a row of the Feed does, to answer.
    case card(FeedEntry)
    /// No listed card is the one the link names. `now` is what its id asks by now, if one
    /// card does: to read, since the notification was not about it.
    case gone(now: FeedEntry?)
    /// Cards of more than one machine (or several kept answers) fit: none is opened, so no
    /// answer goes to the wrong one.
    case several
}

/// One card, as the timeline and the reader show it.
/// An image a card shows (`herdr feed ask --image`), stored on the card's machine. The app
/// fetches it from that machine alone (`HerdrClient.feedImage`), never from the web, and
/// shows it only when its bytes hash to `sha256`.
/// `feed.list`'s images of a card: the well-formed entries, the rest dropped, never failing
/// the card.
fileprivate struct HeldImages: Decodable, Sendable, Equatable {
    let images: [FeedImage]
    init(_ images: [FeedImage]) { self.images = images }
    init(from decoder: Decoder) {
        images = ((try? [Entry](from: decoder)) ?? []).compactMap(\.image)
    }
    private struct Entry: Decodable {
        let image: FeedImage?
        init(from decoder: Decoder) { image = try? FeedImage(from: decoder) }
    }
}

/// A list read item by item: the well-formed ones kept, the rest dropped, never failing the
/// whole `feed.list`.
struct LenientList<Item: Decodable & Sendable & Equatable>: Decodable, Sendable, Equatable {
    let items: [Item]
    init(_ items: [Item]) { self.items = items }
    init(from decoder: Decoder) {
        items = ((try? [Entry](from: decoder)) ?? []).compactMap(\.item)
    }
    private struct Entry: Decodable {
        let item: Item?
        init(from decoder: Decoder) { item = try? Item(from: decoder) }
    }
}

public struct FeedImage: Codable, Sendable, Hashable {
    public let sha256: String
    public let mime: String
    public let size: UInt64
    /// The file's name on the asking machine, without its folder.
    public let name: String

    public init(sha256: String, mime: String, size: UInt64, name: String) {
        (self.sha256, self.mime, self.size, self.name) = (sha256, mime, size, name)
    }

    /// What herdr takes: at most four per card, each at most 5 MiB.
    public static let maxPerCard = 4
    public static let maxBytes: UInt64 = 5 * 1024 * 1024
    static let extensions = ["image/png": "png", "image/jpeg": "jpg", "image/gif": "gif",
                             "image/webp": "webp", "image/heic": "heic"]

    /// For Quick Look, which tells a file's type by its extension.
    public var fileExtension: String { Self.extensions[mime] ?? "img" }

    /// A card's images as herdr lists them, as far as they are well formed: a sha256, an image type herdr
    /// stores, a size within its limit.
    static func valid(_ listed: [FeedImage]) -> [FeedImage] {
        var seen = Set<String>()
        // Each image once: its hash is what a row and the cache know it by.
        return listed.filter {
            AgentAvatarImage.isValidSHA256($0.sha256) && extensions[$0.mime] != nil
                && $0.size > 0 && $0.size <= maxBytes && seen.insert($0.sha256).inserted
        }.prefix(maxPerCard).map {
            FeedImage(sha256: $0.sha256, mime: $0.mime, size: $0.size,
                      name: String($0.name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last ?? ""))
        }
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
    /// The text field's placeholder, when the card has its own (`replyPlaceholder`).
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

    /// The id of the question this card asks or answered: herdr lists a kept answer as
    /// `<question>/<answer>`, and keeps a card's images under the question's id.
    public var questionID: String {
        question?.id ?? String(cardID.split(separator: "/", maxSplits: 1).first ?? Substring(cardID))
    }
    public var receipt: FeedReceipt? = nil
    public var wake: FeedWake? = nil
    /// What the machine says is wrong with a card it still serves whole (`FeedCardFile.error`):
    /// why a question can't be answered. Such a card never waits for the owner.
    public var problem: String? = nil
    /// The card's images (`FeedImage`); nil for a card without any, and in history saved
    /// before cards had them.
    public var images: [FeedImage]? = nil
    /// The card's `work` block: the Board's row on the card (`FeedWork`). Nil for a card
    /// without one, or with one whose state this build does not know.
    public var work: FeedWork? = nil
    /// The publisher's account of what happened on the card (`FeedStep`), as listed.
    public var history: [FeedStep]? = nil
    /// The card's revision as listed (`FeedCardFile.revision`).
    public var revision: String? = nil
    /// What the card was published for: `owner/<request>` for a request the owner sent
    /// (`FeedRequest.reference`).
    public var from: String? = nil
    /// An owner's request no card has taken on yet, shown as a card of its own
    /// (`FeedRequest.card`). Nil for every card a machine serves.
    public var request: FeedRequest? = nil
    /// Read by `feed.older`: history, whatever its state or its work said last.
    public var older: Bool? = nil
    public var isOlder: Bool { older == true }

    /// The id the card had when the feed came from one machine: what older read and starred
    /// marks, and a question push, name it by.
    public var legacyID: String { source + "/" + cardID }

    /// Whether the card asks the owner something.
    public var asks: Bool { !actions.isEmpty || input != nil }

    /// The reply field's placeholder. Every card that asks takes the owner's own words, with or
    /// without an `input` of its own; nil for a card that asks nothing.
    public var replyPlaceholder: String? {
        guard asks else { return nil }
        let own = input?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return own.isEmpty ? "输入回复或补充说明…" : own
    }

    /// Asks only to be acknowledged: its one button is 知道了 (`ack`). Nothing to decide, whether
    /// or not it has an `input` too.
    public var isAckOnly: Bool {
        guard actions.count == 1, let only = actions.first else { return false }
        return only.id == "ack" || only.label.trimmingCharacters(in: .whitespacesAndNewlines) == "知道了"
    }

    /// Still waiting for the owner. A herdr with receipts says so itself (`unanswered`, the
    /// cards its badge counts). For an older one: it asks, and is neither answered, settled
    /// by its script, nor expired. An answer just sent from here, or an expiry passed since
    /// the listing, ends the wait before the machine says so.
    public func isPending(at now: Date = Date()) -> Bool {
        guard !isOlder, reply == nil, problem == nil, !isExpired(at: now) else { return false }
        if let state { return state == .unanswered }
        return asks && outcome == nil
    }

    /// Answered, and the asker has yet to report that it is done.
    public var isWaitingForAsker: Bool { !isOlder && state?.isWaitingForAsker ?? false }

    /// The card as its source wrote it and the owner reads and answers it, as bytes:
    /// everything but what happened to it since (reply, outcome, marks, state, receipt). An
    /// answer is for the card that read like this; a card without a generation that is
    /// rewritten under its id reads otherwise, and only this tells.
    public var shown: [[UInt8]] {
        let none = "\u{0}"
        func stamp(_ date: Date?) -> String { date.map { String($0.timeIntervalSince1970) } ?? none }
        let parts = [title, body, summary ?? none, link?.absoluteString ?? none, stamp(date), stamp(expires),
                     input ?? none, confirm ?? none, asker.map { [$0.session, $0.paneID, $0.agent].joined(separator: none) } ?? none]
        // Images only when there are any, so a card without them reads as it did before.
        let pictures = (images ?? []).map(\.sha256)
        return (parts + actions.flatMap { [$0.id, $0.label, $0.role ?? none] } + pictures + (work?.shown ?? []))
            .map { Array($0.utf8) }
    }

    /// The asking this card is of (`FeedAsking`): the same for a question and for the answer
    /// kept for it, another for the same id asked again. A card without a `question` is
    /// its own.
    public var asking: FeedAsking {
        FeedAsking(machine: machine, source: source, question: question?.id ?? cardID,
                   generation: question?.generation)
    }

    /// A kept answer, not the card as it stands; its work block is history. A herdr with
    /// receipts names its question (`question.id != cardID`). Without one: an answer kept as
    /// `<id>/<answer>`, or herdr's own copy of an answered card its script removed,
    /// `<id>@<time>` (an older herdr sends neither `state` nor `question`).
    public var isKept: Bool {
        if let question { return question.id != cardID }
        if cardID.contains("/") { return true }
        guard reply != nil, let at = cardID.lastIndex(of: "@") else { return false }
        let time = cardID[cardID.index(after: at)...]
        return !time.isEmpty && time.allSatisfy(\.isASCII) && time.allSatisfy(\.isNumber)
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
            .map { FeedReply(action: $0.action, text: $0.text, at: $0.at.flatMap(parseDate), answer: $0.answer,
                             images: $0.images.map { FeedImage.valid($0.items) }) }
        let body = card.body ?? ""
        let title = card.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = file.source + "/" + file.id
        var entry = FeedEntry(
            id: machine.map { $0 + "|" + name } ?? name, source: file.source, cardID: file.id,
            title: title.isEmpty ? file.id : title, body: body,
            summary: card.summary?.isEmpty == false ? card.summary : nil,
            date: card.date.flatMap(parseDate), link: card.link.flatMap { URL(string: $0) },
            actions: card.actions ?? [], input: card.input, confirm: card.confirm,
            expires: card.expires.flatMap(parseDate), outcome: card.outcome, reply: reply, machine: machine,
            asker: card.asker?.value, read: file.read, state: file.state, question: file.question,
            receipt: file.receipt, wake: file.wake, problem: file.error)
        let images = FeedImage.valid(file.heldImages)
        entry.images = images.isEmpty ? nil : images
        entry.work = card.work?.value?.work
        entry.history = file.steps.flatMap { $0.isEmpty ? nil : $0 }
        entry.revision = file.revision
        entry.from = card.from?.value?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        return entry
    }

    /// What a tapped notification opens, on any herdr. `card` is the name the notification
    /// carries, `source/id` as its herdr wrote it (a kept answer's is `source/id/answer`),
    /// and `generation` the asking a herdr with receipts announced (`feed_generation`).
    /// Names and generations are compared byte for byte.
    ///
    /// `machine` is the install id of the herdr that sent it (`feed_machine`; nil from an
    /// older one), and `installs` the install id of each saved machine, by the id its cards
    /// carry (`FeedEntry.machine`), as far as the phone knows them. A named machine's cards
    /// alone fit; when no saved machine is known to be it, those of the machines whose
    /// install id is not known. Without a name every machine's cards may fit.
    public static func match(_ card: String, generation: String?, machine: String? = nil,
                             installs: [String: String] = [:], in entries: [FeedEntry]) -> FeedLinkMatch {
        let name = Array(card.utf8)
        func install(_ entry: FeedEntry) -> String? { entry.machine.flatMap { installs[$0] } }
        let sender = machine.flatMap { installs.values.contains($0) ? $0 : nil }
        // One machine saved twice lists each card twice: once is enough.
        var seen = Set<[[UInt8]]>()
        let listed = entries.filter { entry in
            guard machine == nil || install(entry) == sender else { return false }
            return seen.insert([install(entry) ?? entry.machine ?? "", entry.legacyID].map { Array($0.utf8) }).inserted
        }
        // A card's own name, a kept answer's included, and the answers kept for a question
        // of that name.
        let live = listed.filter { Array($0.legacyID.utf8) == name }
        let kept = listed.filter { $0.answeredQuestion.map { Array($0.utf8) == name } ?? false }
        // What fits: the announced asking, or with none announced the cards of that name
        // (the answers kept for it when none is listed).
        let fits: [FeedEntry]
        if let generation {
            let announced = Array(generation.utf8)
            fits = (live + kept).filter { $0.question.map { Array($0.generation.utf8) == announced } ?? false }
        } else {
            fits = live.isEmpty ? kept : live
        }
        switch fits.count {
        case 1: return .card(fits[0])
        case 0: return .gone(now: live.count == 1 ? live[0] : nil)
        default: return .several
        }
    }

    /// Whether an answer tapped on `shown` (the card as the owner saw it) may be sent. Only
    /// to the card its machine lists now: `listed` is what the feed holds for `shown`'s
    /// asking, and `machineListed` says that its machine has listed its feed in this run of
    /// the app, so `listed` is not what the phone kept from an earlier run. The listed card
    /// must be that asking under the same id, read the same (`FeedEntry.shown`), and wait
    /// for the owner. The answer then goes the way the listed card's herdr takes it; a card
    /// that a herdr with states showed is not answered the old way.
    public static func takesAnswer(_ shown: FeedEntry, listed: FeedEntry?, machineListed: Bool) -> Bool {
        guard let listed, machineListed else { return false }
        return listed.asking == shown.asking && Array(listed.id.utf8) == Array(shown.id.utf8)
            && listed.shown == shown.shown && listed.isPending()
            && (listed.state != nil || shown.state == nil)
    }

    /// The owner's stars, as the machines serve those cards now. A star is on an asking
    /// (`FeedAsking`), not on a card id: a starred question that has been answered is served
    /// as the answer kept for it, under another id, and the star goes with it; the same id
    /// asked again is another question and does not take the star. A star keeps the whole
    /// card, so it outlives the feed dropping it; from a herdr with receipts that copy
    /// follows the card while it is served, so it ends on the last the machine said of it.
    ///
    /// A herdr with states lists two cards under another asking than the star's: a question
    /// starred before its herdr had states (it has a generation now), and an answer kept
    /// without receipts (`<id>/<answer>`, with no `question`). Such a star goes to the one
    /// card of its machine, source and question id that reads the same (`FeedEntry.shown`),
    /// when there is exactly one. Any other star whose asking is not served keeps its copy.
    public static func stars(_ stars: [FeedEntry], servedAs entries: [FeedEntry]) -> [FeedEntry] {
        let served = Dictionary(entries.map { ($0.asking, $0) }, uniquingKeysWith: { a, _ in a })
        return stars.map { star in
            if let now = served[star.asking] { return now.state == nil ? star : now }
            let id = Array(star.cardID.utf8)
            let same = entries.filter { now in
                let name = Array(now.cardID.utf8)
                return now.state != nil && now.asking.machine == star.asking.machine
                    && now.asking.source == star.asking.source && now.shown == star.shown
                    // herdr's names hold no "/": `id/answer` is an answer kept for `id`.
                    && (now.question == nil ? name.starts(with: id + [UInt8(ascii: "/")])
                                            : star.state == nil && name == id)
            }
            return same.count == 1 ? same[0] : star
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
    ///
    /// Kept by text: a thread is ranked by every date in its history, so a feed built again
    /// parses the same few thousand dates, and a formatter takes tens of microseconds for each.
    static func parseDate(_ text: String) -> Date? {
        if let known = parsedDates.object(forKey: text as NSString) { return known.date }
        let date = isoFormatters.lazy.compactMap { $0.date(from: text) }.first
        parsedDates.setObject(ParsedDate(date), forKey: text as NSString)
        return date
    }

    private final class ParsedDate {
        let date: Date?
        init(_ date: Date?) { self.date = date }
    }

    /// Thread-safe, as `NSCache` is: cards are read off the main thread.
    private static let parsedDates: NSCache<NSString, ParsedDate> = {
        let cache = NSCache<NSString, ParsedDate>()
        cache.countLimit = 20_000
        return cache
    }()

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
        let work: Lenient<FeedWork.Wire>?
        let from: Lenient<String>?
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
        let answer: String?
        /// Read image by image: one malformed never loses the answer.
        let images: LenientList<FeedImage>?

        enum CodingKeys: String, CodingKey { case action, text, at, answer, images }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            action = try fields.decodeIfPresent(String.self, forKey: .action)
            text = try fields.decodeIfPresent(String.self, forKey: .text)
            at = try fields.decodeIfPresent(String.self, forKey: .at)
            answer = try? fields.decodeIfPresent(String.self, forKey: .answer)
            images = try? fields.decodeIfPresent(LenientList<FeedImage>.self, forKey: .images)
        }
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
