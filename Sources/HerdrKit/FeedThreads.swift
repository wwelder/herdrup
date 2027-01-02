import Foundation

// The Unified Feed (#106): one card is one workstream. A card's thread is
// every entry of its source whose id, up to any `/`, is the card's id (the card it asks now and
// the answers kept for it), plus what the owner said about it (`feed.discuss`, `FeedMessage`)
// and what its publisher wrote in its `history`. herdr decides nothing from a card's `work`
// block or its history, so the app sorts the threads into the owner's four buckets itself:
// what needs the owner, what is blocked elsewhere, what is moving, and what is settled.

/// The Board's row, on the card: what its publisher says about the workstream (the card's
/// optional `work` field). Each field is read on its own; one of the wrong type is dropped.
public struct FeedWork: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable { case moving, blocked, done }

    public var state: State
    /// 1 is first; fractions allowed.
    public var priority: Double?
    /// Who or what it waits on. `you:`, `你:` or `owner:` in front: it waits for the owner.
    public var blockedOn: String?
    public var blockedSince: Date?
    /// A scheduled wait: shown as "until …", never as the longest block.
    public var until: Date?
    /// The last verified progress, and when.
    public var progress: String?
    public var progressAt: Date?
    public var next: String?
    /// Display text, already in the publisher's zone.
    public var eta: String?
    /// The pane or worker carrying it now.
    public var agent: String?
    public var endedAt: Date?
    public var deliveredAt: Date?
    /// The owner's order (`FeedOrder.orderAt`) this priority already reflects: an order no
    /// newer than this is the publisher's now.
    public var orderAt: Date?

    public init(state: State, priority: Double? = nil, blockedOn: String? = nil, blockedSince: Date? = nil,
                until: Date? = nil, progress: String? = nil, progressAt: Date? = nil, next: String? = nil,
                eta: String? = nil, agent: String? = nil, endedAt: Date? = nil, deliveredAt: Date? = nil,
                orderAt: Date? = nil) {
        (self.state, self.priority, self.blockedOn, self.blockedSince, self.until) = (state, priority, blockedOn, blockedSince, until)
        (self.progress, self.progressAt, self.next, self.eta, self.agent) = (progress, progressAt, next, eta, agent)
        (self.endedAt, self.deliveredAt, self.orderAt) = (endedAt, deliveredAt, orderAt)
    }

    /// The work as part of what the card asks (`FeedEntry.shown`): every field but those that
    /// report progress and move on while the owner reads. A field added later counts unless
    /// it is named here.
    static let live: Set<String> = ["progress", "progressAt", "eta", "agent", "priority", "orderAt"]

    var shown: [String] {
        Mirror(reflecting: self).children.compactMap { child in
            guard let label = child.label, !Self.live.contains(label) else { return nil }
            return "work." + label + "=" + String(describing: child.value)
        }
    }

    /// Blocked on the owner: bucket 1 even without a question.
    public var waitsForOwner: Bool {
        guard state == .blocked, let on = blockedOn?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return ["you:", "你:", "你：", "owner:"].contains { on.hasPrefix($0) }
    }

    /// The card's `work` as published: any field of the wrong type is dropped, and a block
    /// without a state this build knows is no work at all.
    struct Wire: Decodable {
        let work: FeedWork?

        private enum Key: String, CodingKey {
            case state, priority, until, progress, next, eta, agent
            case blockedOn = "blocked_on", blockedSince = "blocked_since", progressAt = "progress_at"
            case endedAt = "ended_at", deliveredAt = "delivered_at", orderAt = "order_at"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            guard let state = (try? fields.decode(String.self, forKey: .state)).flatMap(State.init) else {
                work = nil
                return
            }
            func text(_ key: Key) -> String? {
                (try? fields.decode(String.self, forKey: key))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    .nilIfEmpty
            }
            func date(_ key: Key) -> Date? { text(key).flatMap(FeedCards.parseDate) }
            // A priority is a place in a list: a finite number a badge can show, or none.
            let priority = (try? fields.decode(Double.self, forKey: .priority)).flatMap { abs($0) <= 1_000_000 ? $0 : nil }
            work = FeedWork(state: state, priority: priority,
                            blockedOn: text(.blockedOn), blockedSince: date(.blockedSince), until: date(.until),
                            progress: text(.progress), progressAt: date(.progressAt), next: text(.next),
                            eta: text(.eta), agent: text(.agent), endedAt: date(.endedAt),
                            deliveredAt: date(.deliveredAt), orderAt: date(.orderAt))
        }
    }
}

/// One step of a card's `history`, as its publisher wrote it (herdr `FeedHistoryStep`).
public struct FeedStep: Codable, Sendable, Hashable {
    public let at: String
    public let kind: String
    public let text: String?
    public let by: String?
    public let generation: String?
    /// The owner's message (`FeedMessage.message`) this step answers.
    public let re: String?

    public init(at: String, kind: String, text: String? = nil, by: String? = nil, generation: String? = nil,
                re: String? = nil) {
        (self.at, self.kind, self.text, self.by, self.generation, self.re) = (at, kind, text, by, generation, re)
    }

    public var date: Date? { FeedCards.parseDate(at) }

    /// The step by its bytes: two steps Swift's `==` takes for one (a `re` token composed or
    /// decomposed) stay two.
    var exact: String {
        [at, kind, text ?? "\u{0}", by ?? "\u{0}", generation ?? "\u{0}", re ?? "\u{0}"].map(FeedThreads.exact).joined(separator: ".")
    }
}

/// Something the owner said about a card without answering it (`feed.discuss`): written once
/// by herdr, never an answer. Its publisher replies with a `history` step whose `re` names it.
public struct FeedMessage: Codable, Sendable, Hashable, Identifiable {
    public let source: String
    /// The card's own id, without any `/<answer>`.
    public let id: String
    /// The message's token.
    public let message: String
    public let at: String
    public let text: String
    public let generation: String?
    /// Images herdr keeps with the message (`feed.image` with `message`), on a herdr that
    /// takes them.
    public let images: [FeedImage]?

    public init(source: String, id: String, message: String, at: String, text: String, generation: String? = nil,
                images: [FeedImage]? = nil) {
        (self.source, self.id, self.message, self.at, self.text, self.generation, self.images) =
            (source, id, message, at, text, generation, images)
    }

    public var date: Date? { FeedCards.parseDate(at) }

    enum CodingKeys: String, CodingKey { case source, id, message, at, text, generation, images }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        source = try fields.decode(String.self, forKey: .source)
        id = try fields.decode(String.self, forKey: .id)
        message = try fields.decode(String.self, forKey: .message)
        at = try fields.decode(String.self, forKey: .at)
        text = try fields.decode(String.self, forKey: .text)
        generation = try? fields.decodeIfPresent(String.self, forKey: .generation)
        let images = FeedImage.valid((try? fields.decodeIfPresent(LenientList<FeedImage>.self, forKey: .images))??.items ?? [])
        self.images = images.isEmpty ? nil : images
    }
}

/// The owner's four buckets, in the order the Feed shows them.
public enum FeedBucket: Int, Comparable, Sendable, CaseIterable {
    /// 需要你: a question or an ack waits for the owner, or the work is blocked on them.
    case needsYou
    /// 卡在别处: blocked on someone else, an asker that owes a receipt, or a card in error.
    case blocked
    /// 进行中: moving, or the asker is acting on the owner's answer.
    case moving
    /// 已读与完成: everything else, newest activity first.
    case settled

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var title: String {
        switch self {
        case .needsYou: return "需要你"
        case .blocked: return "卡在别处"
        case .moving: return "进行中"
        case .settled: return "已读与完成"
        }
    }
}

/// The owner's order of one source's cards (`feed.order`), as its machine keeps it: card ids,
/// top first, until the source's publisher applies it (`FeedWork.orderAt` at least as new).
public struct FeedOrder: Decodable, Sendable, Equatable {
    public let source: String
    public let order: [String]
    /// When the machine set it, exactly as served: what `feed.order` takes back as
    /// `base_order_at`. Empty for a move not written yet.
    public let orderAt: String

    public init(source: String, order: [String], orderAt: String) {
        (self.source, self.order, self.orderAt) = (source, order, orderAt)
    }

    /// A move not written yet, or a time this build can't read, counts as newest.
    public var at: Date { FeedCards.parseDate(orderAt) ?? .distantFuture }

    enum CodingKeys: String, CodingKey {
        case source, order
        case orderAt = "order_at"
    }
}

/// Something the owner asked a source to take on (`feed.create`), as its machine keeps it. A
/// source takes it on by publishing a card whose `from` is `owner/<request>`.
public struct FeedRequest: Codable, Sendable, Equatable, Hashable {
    public let request: String
    public let source: String
    public let title: String
    public let body: String
    public let at: String
    /// The owner's images, for `feed.image` with `id` and `token` the request's token.
    public let images: [FeedImage]?

    public init(request: String, source: String, title: String, body: String, at: String, images: [FeedImage]? = nil) {
        (self.request, self.source, self.title, self.body, self.at, self.images) = (request, source, title, body, at, images)
    }

    enum CodingKeys: String, CodingKey { case request, source, title, body, at, images }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        (request, source, title) = try (fields.decode(String.self, forKey: .request),
                                        fields.decode(String.self, forKey: .source),
                                        fields.decode(String.self, forKey: .title))
        body = (try? fields.decodeIfPresent(String.self, forKey: .body)) ?? ""
        at = try fields.decode(String.self, forKey: .at)
        images = (try? fields.decodeIfPresent(LenientList<FeedImage>.self, forKey: .images)).flatMap { $0 }
            .map { FeedImage.valid($0.items) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// What the card a source publishes for it carries as its `from`.
    public var reference: String { "owner/" + request }

    /// The request as a card of its own in 进行中, until a source takes it on: its title and
    /// body, its images (served under its token), sent at `at`.
    public func card(machine: String?) -> FeedEntry {
        let date = FeedCards.parseDate(at)
        let name = source + "/" + request
        var entry = FeedEntry(id: machine.map { $0 + "|" + name } ?? name, source: source, cardID: request, title: title,
                              body: body, summary: nil, date: date, link: nil, actions: [], input: nil, confirm: nil,
                              expires: nil, outcome: nil, reply: nil, machine: machine)
        entry.images = images
        entry.work = FeedWork(state: .moving, progress: "已发送 · 等待接入", progressAt: date)
        entry.request = self
        return entry
    }
}

/// One card's thread: the card that stands for it now and every round kept under its id.
public struct FeedThread: Identifiable, Sendable, Hashable {
    /// The live card, or with none the newest round.
    public let head: FeedEntry
    /// Every entry of the thread, the head included, oldest first.
    public let members: [FeedEntry]
    public let bucket: FeedBucket
    /// The work as it stands: the live card's work block; nil when only kept answers are
    /// left, whose blocks are history. What buckets, orders and shows the workstream.
    public let work: FeedWork?
    /// The work's priority, or its place in the owner's newer order (`FeedOrder`): its badge,
    /// and the order of threads whose newest events are at the same time.
    public let priority: Double?
    /// The newest event on the thread (`FeedThreads.latest`): what orders every bucket.
    public let updatedAt: Date?
    /// When each reply to the owner on the thread was written (`FeedStep.isReply`), once each.
    public let replies: [Date]
    /// The publisher's steps, the newest list (the head's) first in line.
    public let steps: [FeedStep]
    /// `machine|source/id` of the card itself: what its messages and order go by.
    public let key: String

    /// Waits for no more than the owner's 知道了: after every real question in 需要你.
    public var onlyAck: Bool { bucket == .needsYou && head.isAckOnly && work?.waitsForOwner != true }

    /// The thread by the bytes of its machine, source and id (`key`), for lists and moves.
    public var id: String { key }
    /// How many questions the card has asked (rounds), each under its own generation.
    public var round: Int {
        max(1, Set(members.compactMap { $0.question.map { Array($0.generation.utf8) } }).count)
    }
    /// The answered round before the one shown, for the head's "last time" line.
    public var previous: FeedEntry? {
        // Rounds asked before the head's (members are in asking order), never a later one.
        let before = members.prefix { $0.asking != head.asking }
        return before.filter { $0.reply != nil }.max { ($0.reply?.at ?? .distantPast) < ($1.reply?.at ?? .distantPast) }
    }
}

/// What each thread took longest to work out (its rounds in order, steps and dates), kept from
/// one build of the feed to the next: a reading changes a card or two of some hundreds, and only
/// those are worked out again.
public final class FeedThreadMemory {
    struct Kept {
        let entries: [FeedEntry], messages: [FeedMessage]
        let members: [FeedEntry], steps: [FeedStep], replies: [Date], updatedAt: Date?
        let version: Int
    }
    fileprivate(set) var kept: [String: Kept] = [:]
    private var versions = 0
    public init() {}

    /// Another number whenever the thread `key` or its messages changed: what `FeedSearcher`
    /// keeps its text by.
    public func version(_ key: String) -> Int { kept[key]?.version ?? 0 }

    fileprivate func nextVersion() -> Int { versions += 1; return versions }
}

public enum FeedThreads {
    /// How the owner's messages and threads name a card: its machine, source and own id,
    /// each by its exact bytes.
    public static func key(_ entry: FeedEntry) -> String {
        key(machine: entry.machine, source: entry.source, id: entry.questionID)
    }

    public static func key(machine: String?, source: String, id: String) -> String {
        (machine.map { exact($0) + "|" } ?? "") + exact(source) + "/" + exact(id)
    }

    /// A name as its UTF-8 bytes in hex. herdr tells names apart by their bytes; Swift's `==`
    /// takes "café" composed and decomposed for one.
    public static func exact(_ name: String) -> String {
        func digit(_ value: UInt8) -> UInt8 { value < 10 ? 48 + value : 87 + value }
        return String(unsafeUninitializedCapacity: name.utf8.count * 2) { buffer in
            var at = 0
            for byte in name.utf8 {
                (buffer[at], buffer[at + 1]) = (digit(byte >> 4), digit(byte & 15))
                at += 2
            }
            return at
        }
    }

    /// One entry's bucket on its own (§3.3), the first rule that holds.
    public static func bucket(_ entry: FeedEntry, at now: Date = Date()) -> FeedBucket {
        if entry.isOlder { return .settled }
        if entry.isPending(at: now) || entry.work?.waitsForOwner == true { return .needsYou }
        if entry.state == .overdue || entry.state == .failed || entry.work?.state == .blocked || entry.problem != nil {
            return .blocked
        }
        if entry.work?.state == .moving || entry.state == .answeredWaiting { return .moving }
        return .settled
    }

    /// The feed's cards as threads, sorted into the four buckets and, inside each, the newest
    /// event first (`latest`): a card just answered, discussed or reported on is on top of its
    /// bucket, whatever its priority. In 需要你 the cards that only want a 知道了 come after
    /// every real question (`FeedThread.onlyAck`), however new. Equal times go by priority (none last), then as listed.
    /// `messages` holds the owner's messages by thread `key`; `orders` the owner's orders by
    /// `orderKey`, used where newer than what the source applied. `memory` keeps what an
    /// unchanged thread costs to work out for the next build.
    public static func threads(_ entries: [FeedEntry], messages: [String: [FeedMessage]] = [:],
                               orders: [String: FeedOrder] = [:], at now: Date = Date(),
                               memory: FeedThreadMemory = FeedThreadMemory()) -> [FeedThread] {
        var groups: [String: [FeedEntry]] = [:]
        var firstSeen: [String] = []
        for entry in entries {
            let key = key(entry)
            if groups[key] == nil { firstSeen.append(key) }
            groups[key, default: []].append(entry)
        }
        let before = memory.kept
        memory.kept = [:]
        let threads = firstSeen.map { key -> FeedThread in
            let (listed, said) = (groups[key]!, messages[key] ?? [])
            let kept: FeedThreadMemory.Kept
            if let old = before[key], old.entries == listed, old.messages == said {
                kept = old
            } else {
                let members = listed.sorted(by: roundOrder)
                let steps = steps(head(members), members)
                // What was replied on an older card is history: neither new nor seen.
                let live = members.filter { !$0.isOlder }
                let replied = live.count == members.count ? steps : live.isEmpty ? [] : Self.steps(head(live), live)
                kept = .init(entries: listed, messages: said, members: members, steps: steps,
                             replies: replied.filter(\.isReply).compactMap(\.date), updatedAt: latest(members, messages: said),
                             version: memory.nextVersion())
            }
            memory.kept[key] = kept
            let members = kept.members
            // The card it asks now; with none, the round asked last (not the one a late
            // receipt touched last).
            let head = head(members)
            // Every round's own state counts, whatever later rounds did and whether or not its
            // reply could be read: an answer still with its asker keeps the workstream moving,
            // an overdue or failed one blocks it, until that asker reports.
            let rounds = members.map { round in
                round.isOlder ? FeedBucket.settled
                    : round.state == .overdue || round.state == .failed ? .blocked
                    : round.state == .answeredWaiting ? .moving : .settled
            }
            // The work is the live card's. A kept answer's work block is what the card said when
            // it was asked, not what the work is now.
            let work = head.isKept || head.isOlder ? nil : head.work
            var current = head
            current.work = work
            let bucket = ([bucket(current, at: now)] + rounds).min()!
            return FeedThread(head: head, members: members, bucket: bucket, work: work,
                              priority: work?.priority, updatedAt: kept.updatedAt,
                              replies: kept.replies, steps: kept.steps, key: key)
        }
        return withOwnerOrder(threads, orders: orders, applied: applied(entries.filter { !$0.isOlder })).enumerated().sorted { a, b in
            let (x, y) = (a.element, b.element)
            if x.bucket != y.bucket { return x.bucket < y.bucket }
            if x.onlyAck != y.onlyAck { return y.onlyAck }
            switch (x.updatedAt, y.updatedAt) {
            case let (p?, q?) where p != q: return p > q
            case (.some, nil): return true
            case (nil, .some): return false
            default: break
            }
            switch (x.priority, y.priority) {
            case let (p?, q?) where p != q: return p < q
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// A thread's newest event: the card published (its date), an answer, a receipt, a
    /// publisher's step or reply, an owner's message, and the work's progress, block, delivery
    /// or end. Not `order_at`: one order stamps every card of its source.
    static func latest(_ members: [FeedEntry], messages: [FeedMessage]) -> Date? {
        var dates: [Date?] = messages.map(\.date)
        for entry in members {
            let work = entry.work
            dates += [entry.reply?.at, entry.receipt?.date, work?.progressAt, work?.deliveredAt, work?.endedAt,
                      work?.blockedSince]
            dates += (entry.history ?? []).map(\.date)
            dates.append(askedAt(entry))
        }
        return dates.compactMap { $0 }.max()
    }

    /// The publisher's steps, each once: the rounds repeat the card's history.
    /// The card that stands for the thread: what its machine lists before what is older, the
    /// live card before the kept answers, and the newest.
    private static func head(_ members: [FeedEntry]) -> FeedEntry {
        let listed = members.filter { !$0.isOlder }, from = listed.isEmpty ? members : listed
        return from.last { !$0.isKept } ?? from.last!
    }

    private static func steps(_ head: FeedEntry, _ members: [FeedEntry]) -> [FeedStep] {
        var seen = Set<String>()
        return ([head] + members).flatMap { $0.history ?? [] }.filter { seen.insert($0.exact).inserted }
    }

    /// The source an order is for: `machine|source`, by their bytes.
    public static func orderKey(_ entry: FeedEntry) -> String {
        orderKey(machine: entry.machine, source: entry.source)
    }

    public static func orderKey(machine: String?, source: String) -> String {
        (machine.map { exact($0) + "|" } ?? "") + exact(source)
    }

    /// The newest order each source's live cards say their publisher applied, by `orderKey`.
    static func applied(_ entries: [FeedEntry]) -> [String: Date] {
        var applied: [String: Date] = [:]
        for entry in entries where !entry.isKept {
            guard let at = entry.work?.orderAt else { continue }
            applied[orderKey(entry)] = max(applied[orderKey(entry)] ?? at, at)
        }
        return applied
    }

    /// The owner's order, where newer than what the source applied: the cards it lists take
    /// places 1…n, the source's other prioritised cards follow in their old order.
    private static func withOwnerOrder(_ threads: [FeedThread], orders: [String: FeedOrder],
                                       applied: [String: Date]) -> [FeedThread] {
        var result = threads
        for (source, order) in orders where order.at > (applied[source] ?? .distantPast) {
            let place = Dictionary(order.order.enumerated().map { (exact($1), $0) }, uniquingKeysWith: { a, _ in a })
            let mine = result.indices.filter { orderKey(result[$0].head) == source && result[$0].priority != nil }
            func at(_ index: Int) -> Int { place[exact(result[index].head.questionID)] ?? .max }
            let ranked = mine.sorted { (at($0), result[$0].priority!) < (at($1), result[$1].priority!) }
            for (rank, index) in ranked.enumerated() {
                let t = result[index]
                result[index] = FeedThread(head: t.head, members: t.members, bucket: t.bucket, work: t.work,
                                           priority: Double(rank + 1), updatedAt: t.updatedAt, replies: t.replies, steps: t.steps, key: t.key)
            }
        }
        return result
    }

    /// The order a drag leaves: `ids` with the ones at `from` moved to before `to`, as
    /// `List.onMove` reports it.
    public static func moved(_ ids: [String], from: IndexSet, to: Int) -> [String] {
        var ids = ids
        let picked = from.sorted().map { ids[$0] }
        for index in from.sorted(by: >) { ids.remove(at: index) }
        let target = to - from.filter { $0 < to }.count
        ids.insert(contentsOf: picked, at: max(0, min(target, ids.count)))
        return ids
    }

    /// Rounds in the order they were asked: by the card's date (one not dated yet is newest),
    /// then by when each was answered (unanswered after), the live card last of all.
    static func roundOrder(_ a: FeedEntry, _ b: FeedEntry) -> Bool {
        func rank(_ e: FeedEntry) -> (Date, Date, Int) {
            (askedAt(e) ?? .distantFuture, e.reply?.at ?? .distantFuture, e.isKept ? 0 : 1)
        }
        let (x, y) = (rank(a), rank(b))
        return x.0 != y.0 ? x.0 < y.0 : x.1 != y.1 ? x.1 < y.1 : x.2 < y.2
    }

    /// When an entry's question was asked: the card's date.
    static func askedAt(_ entry: FeedEntry) -> Date? { entry.date ?? entry.reply?.at }

    /// How long a request no card has taken on still shows as a card of its own.
    // ponytail: herdr keeps a request 90 days and never marks it taken, so one whose card has
    // since left the feed would come back; a week bounds that. Remember taken requests on the
    // device if a week proves too short or too long.
    public static let requestWindow: TimeInterval = 7 * 24 * 3600

    /// One machine's requests that none of its `cards` was published for (`from` is the
    /// request's `reference`, byte for byte), sent within `requestWindow`, as cards of their own.
    public static func waitingRequests(_ requests: [FeedRequest], cards: [FeedEntry], machine: String?,
                                       at now: Date = Date()) -> [FeedEntry] {
        let taken = Set(cards.compactMap { $0.from.map(exact) })
        return requests.filter { request in
            !taken.contains(exact(request.reference))
                && FeedCards.parseDate(request.at).map { now.timeIntervalSince($0) < requestWindow } ?? true
        }.map { $0.card(machine: machine) }
    }

    /// `messages` (by thread `key`) with those the owner sent on a request moved to the card of
    /// `cards` published for it, oldest first with that card's own. herdr keeps them under the
    /// request's token, whichever card, of whichever source, takes it on.
    public static func followingRequests(_ messages: [String: [FeedMessage]], cards: [FeedEntry]) -> [String: [FeedMessage]] {
        var result = messages
        for card in cards {
            guard let from = card.from, from.hasPrefix("owner/") else { continue }
            let machine = card.machine.map { exact($0) + "|" } ?? "", request = "/" + exact(String(from.dropFirst("owner/".count)))
            let own = key(card)
            // A card's rounds all name the request: the first one moves its messages.
            for sent in result.keys where sent != own && sent.hasPrefix(machine) && sent.hasSuffix(request) {
                let moved = (result[own] ?? []) + (result.removeValue(forKey: sent) ?? [])
                result[own] = moved.enumerated().sorted {
                    let (a, b) = ($0.element.date ?? .distantPast, $1.element.date ?? .distantPast)
                    return a != b ? a < b : $0.offset < $1.offset
                }.map(\.element)
            }
        }
        return result
    }
}

/// One line of a card's "历史与进展": asked, answered, a receipt, a publisher's step, or
/// something the owner said and the reply to it.
public struct FeedEvent: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        case asked, answered, receipt(done: Bool), step(String), message, reply
    }

    public let id: String
    public let at: Date?
    public let kind: Kind
    public let by: String?
    public let text: String
    /// The round (1…n) it belongs to, when known.
    public let round: Int?
    /// For an owner's message: its token, images, and whether its publisher has replied.
    public var message: FeedMessage? = nil
    public var answered = false
    /// The images the owner sent with an answer or a message, and the token `feed.image`
    /// serves them by.
    public var images: [FeedImage]? = nil
    public var imageToken: String? = nil

    public init(id: String, at: Date?, kind: Kind, by: String?, text: String, round: Int?) {
        (self.id, self.at, self.kind, self.by, self.text, self.round) = (id, at, kind, by, text, round)
    }
}

extension FeedThread {
    /// Everything that happened on the card, oldest first: each round's question, answer and
    /// receipt (herdr's), the publisher's steps, and the owner's messages with their replies.
    /// Ties keep that order: asked < answered < message < receipt < steps.
    public func timeline(messages: [FeedMessage]) -> [FeedEvent] {
        let generations = members.compactMap { $0.question.map { FeedThreads.exact($0.generation) } }.reduce(into: [String]()) {
            if !$0.contains($1) { $0.append($1) }
        }
        func round(_ generation: String?) -> Int? {
            generation.flatMap { generations.firstIndex(of: FeedThreads.exact($0)).map { $0 + 1 } }
        }
        var events: [(rank: Int, event: FeedEvent)] = []
        var asked = Set<String>()
        for entry in members {
            let r = round(entry.question?.generation)
            let askKey = FeedThreads.exact(entry.question?.generation ?? entry.id)
            if asked.insert(askKey).inserted, entry.asks || entry.question != nil {
                events.append((0, FeedEvent(id: "asked:" + askKey, at: FeedThreads.askedAt(entry), kind: .asked,
                                            by: entry.asker.map { $0.agent.isEmpty ? $0.paneID : $0.agent },
                                            text: entry.title, round: r)))
            }
            if let reply = entry.reply, let summary = entry.replySummary {
                var event = FeedEvent(id: "answered:" + FeedThreads.exact(entry.id), at: reply.at, kind: .answered, by: "owner",
                                      text: summary, round: r)
                if let token = reply.answer { (event.images, event.imageToken) = (reply.images, token) }
                events.append((1, event))
            }
            if let receipt = entry.receipt {
                let done = entry.state != .failed
                events.append((3, FeedEvent(id: "receipt:" + FeedThreads.exact(entry.id), at: receipt.date, kind: .receipt(done: done),
                                            by: receipt.by, text: receipt.text, round: r)))
            }
        }
        let replied = Set(steps.compactMap(\.re).map(FeedThreads.exact))
        for message in messages {
            var event = FeedEvent(id: "message:" + FeedThreads.exact(message.message), at: message.date, kind: .message, by: "owner",
                                  text: message.text, round: round(message.generation))
            event.message = message
            (event.images, event.imageToken) = (message.images.map(FeedImage.valid), message.message)
            event.answered = replied.contains(FeedThreads.exact(message.message))
            events.append((2, event))
        }
        for (index, step) in steps.enumerated() {
            events.append((4, FeedEvent(id: "step:\(index):" + step.exact, at: step.date,
                                        kind: step.re == nil ? .step(step.kind) : .reply, by: step.by,
                                        text: step.text ?? step.kind, round: round(step.generation))))
        }
        return events.enumerated().sorted { a, b in
            switch (a.element.event.at, b.element.event.at) {
            case let (x?, y?) where x != y: return x < y
            case (nil, .some): return false
            case (.some, nil): return true
            default: return (a.element.rank, a.offset) < (b.element.rank, b.offset)
            }
        }.map(\.element.event)
    }
}

/// A stretch of time in its two largest units: "12 min", "3 h 12 min", "2 d 5 h".
public enum FeedTime {
    public static func span(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int(seconds)) / 60
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 48 * 60 { return "\(minutes / 60) h \(minutes % 60) min" }
        return "\(minutes / 1440) d \(minutes / 60 % 24) h"
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// The owner's messages sent from this device that wait for their reply (a step whose `re`
/// names them): while any does, the open Feed reads every `interval`, each for `window` at most.
public struct FeedAwaiting: Sendable, Equatable {
    public static let interval: UInt64 = 2
    public static let window: TimeInterval = 180
    /// When each went, by its token's exact bytes.
    private var sent: [String: Date] = [:]

    public init() {}

    public mutating func add(_ token: String, at date: Date) { sent[FeedThreads.exact(token)] = date }

    /// Drops the messages `steps` reply to, and those older than `window`. True while any is left.
    public mutating func settle(steps: [FeedStep], now: Date) -> Bool {
        let replied = Set(steps.compactMap(\.re).map(FeedThreads.exact))
        sent = sent.filter { !replied.contains($0.key) && now.timeIntervalSince($0.value) < Self.window }
        return !sent.isEmpty
    }

    public func waits(_ token: String) -> Bool { sent[FeedThreads.exact(token)] != nil }
}
