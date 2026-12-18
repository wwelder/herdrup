import Foundation

// The Unified Feed (baseco/engineering-ops#106): one card is one workstream. A card's thread is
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
    /// The owner's order this priority already reflects.
    public var orderAt: Date?

    public init(state: State, priority: Double? = nil, blockedOn: String? = nil, blockedSince: Date? = nil,
                until: Date? = nil, progress: String? = nil, progressAt: Date? = nil, next: String? = nil,
                eta: String? = nil, agent: String? = nil, endedAt: Date? = nil, deliveredAt: Date? = nil,
                orderAt: Date? = nil) {
        (self.state, self.priority, self.blockedOn, self.blockedSince, self.until) = (state, priority, blockedOn, blockedSince, until)
        (self.progress, self.progressAt, self.next, self.eta, self.agent) = (progress, progressAt, next, eta, agent)
        (self.endedAt, self.deliveredAt, self.orderAt) = (endedAt, deliveredAt, orderAt)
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

/// The owner's drag order for one source's workstreams, kept until the publisher applies it
/// (`work.order_at` at least as new).
public struct FeedOrder: Codable, Sendable, Equatable {
    public var order: [String]
    public var at: Date

    public init(order: [String], at: Date) {
        self.order = order
        self.at = at
    }
}

/// One card's thread: the card that stands for it now and every round kept under its id.
public struct FeedThread: Identifiable, Sendable, Hashable {
    /// The live card, or with none the newest round.
    public let head: FeedEntry
    /// Every entry of the thread, the head included, oldest first.
    public let members: [FeedEntry]
    public let bucket: FeedBucket
    /// The order inside buckets 1–3: the work's priority, or the owner's newer order.
    public let priority: Double?
    /// The newest activity: what orders bucket 4.
    public let updatedAt: Date?

    /// The thread by the bytes of its machine, source and id (`key`), for lists and moves.
    public var id: String { key }
    /// `machine|source/id` of the card itself: what its messages and order go by.
    public var key: String { FeedThreads.key(head) }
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
    /// The publisher's steps, the newest list (the head's) first in line.
    public var steps: [FeedStep] {
        var seen = Set<String>()
        return ([head] + members).flatMap { $0.history ?? [] }.filter { seen.insert($0.exact).inserted }
    }
}

public enum FeedThreads {
    /// How the owner's messages, orders and threads name a card: its machine, source and own id,
    /// each by its exact bytes.
    public static func key(_ entry: FeedEntry) -> String {
        key(machine: entry.machine, source: entry.source, id: entry.questionID)
    }

    public static func key(machine: String?, source: String, id: String) -> String {
        (machine.map { exact($0) + "|" } ?? "") + exact(source) + "/" + exact(id)
    }

    /// The source a drag order is for: `machine|source`, by their bytes.
    public static func orderKey(_ entry: FeedEntry) -> String {
        (entry.machine.map { exact($0) + "|" } ?? "") + exact(entry.source)
    }

    /// A name as its UTF-8 bytes in hex. herdr tells names apart by their bytes; Swift's `==`
    /// takes "café" composed and decomposed for one.
    public static func exact(_ name: String) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: name.utf8.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }

    /// The newest order each source's cards say their publisher applied (`work.order_at`), by `orderKey`.
    public static func applied(_ entries: [FeedEntry]) -> [String: Date] {
        var applied: [String: Date] = [:]
        for entry in entries {
            guard let at = entry.work?.orderAt else { continue }
            applied[orderKey(entry)] = max(applied[orderKey(entry)] ?? at, at)
        }
        return applied
    }

    /// One entry's bucket on its own (§3.3), the first rule that holds.
    public static func bucket(_ entry: FeedEntry, at now: Date = Date()) -> FeedBucket {
        if entry.isPending(at: now) || entry.work?.waitsForOwner == true { return .needsYou }
        if entry.state == .overdue || entry.state == .failed || entry.work?.state == .blocked || entry.problem != nil {
            return .blocked
        }
        if entry.work?.state == .moving || entry.state == .answeredWaiting { return .moving }
        return .settled
    }

    /// The feed's cards as threads, sorted into the four buckets and ordered inside each:
    /// - needs you: priority (none last), then the newest question first;
    /// - blocked: priority, then the longest real block first, then scheduled waits by their end;
    /// - moving: priority, then the newest progress first;
    /// - settled: the newest activity first.
    /// `orders` holds the owner's drag order by `orderKey`, used while newer than what the
    /// source's cards say they applied.
    public static func threads(_ entries: [FeedEntry], orders: [String: FeedOrder] = [:],
                               at now: Date = Date()) -> [FeedThread] {
        var groups: [String: [FeedEntry]] = [:]
        var firstSeen: [String] = []
        for entry in entries {
            let key = key(entry)
            if groups[key] == nil { firstSeen.append(key) }
            groups[key, default: []].append(entry)
        }
        // The owner's order counts while no card of its source says it applied it.
        let applied = applied(entries)
        let threads = firstSeen.map { key -> FeedThread in
            let members = groups[key]!.sorted(by: roundOrder)
            // The card it asks now; with none, the round asked last (not the one a late
            // receipt touched last).
            let head = members.last { !$0.cardID.contains("/") } ?? members.last!
            // The newest round's state counts too: an answer still with its asker keeps the
            // workstream moving, an overdue or failed one blocks it.
            let newest = members.filter { $0.reply != nil }.max { ($0.reply?.at ?? .distantPast) < ($1.reply?.at ?? .distantPast) }
            let bucket = min(bucket(head, at: now), newest.map { round in
                round.state == .overdue || round.state == .failed ? FeedBucket.blocked
                    : round.state == .answeredWaiting ? .moving : .settled
            } ?? .settled)
            let updated = (members.compactMap(activity) + members.flatMap { ($0.history ?? []).compactMap(\.date) }).max()
            return FeedThread(head: head, members: members, bucket: bucket, priority: head.work?.priority, updatedAt: updated)
        }
        let ordered = withOwnerOrder(threads, orders: orders, applied: applied)
        return ordered.enumerated().sorted { a, b in
            let (x, y) = (a.element, b.element)
            if x.bucket != y.bucket { return x.bucket < y.bucket }
            if x.bucket != .settled, x.priority != y.priority {
                switch (x.priority, y.priority) {
                case let (p?, q?): return p < q
                case (.some, nil): return true
                default: return false
                }
            }
            let keys: (Date?, Date?, Bool)
            switch x.bucket {
            case .needsYou: keys = (askedAt(x.head), askedAt(y.head), false)
            case .blocked:
                // Real blocks before scheduled waits; the longest block first; waits by their end.
                let (wx, wy) = (x.head.work?.until, y.head.work?.until)
                if (wx == nil) != (wy == nil) { return wx == nil }
                keys = wx != nil ? (wx, wy, true) : (x.head.work?.blockedSince, y.head.work?.blockedSince, true)
            case .moving: keys = (x.head.work?.progressAt ?? x.updatedAt, y.head.work?.progressAt ?? y.updatedAt, false)
            case .settled: keys = (x.updatedAt, y.updatedAt, false)
            }
            switch (keys.0, keys.1) {
            case let (p?, q?) where p != q: return keys.2 ? p < q : p > q
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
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
                result[index] = FeedThread(head: t.head, members: t.members, bucket: t.bucket,
                                           priority: Double(rank + 1), updatedAt: t.updatedAt)
            }
        }
        return result
    }

    /// Rounds in the order they were asked: by the card's date (one not dated yet is newest),
    /// then by when each was answered (unanswered after), the live card last of all.
    static func roundOrder(_ a: FeedEntry, _ b: FeedEntry) -> Bool {
        func rank(_ e: FeedEntry) -> (Date, Date, Int) {
            (askedAt(e) ?? .distantFuture, e.reply?.at ?? .distantFuture, e.cardID.contains("/") ? 0 : 1)
        }
        let (x, y) = (rank(a), rank(b))
        return x.0 != y.0 ? x.0 < y.0 : x.1 != y.1 ? x.1 < y.1 : x.2 < y.2
    }

    /// When an entry's question was asked: the card's date.
    static func askedAt(_ entry: FeedEntry) -> Date? { entry.date ?? entry.reply?.at }

    /// An entry's own newest activity (§3.3 `updated_at`): its answer, its receipt, the work's
    /// end, and only for a card without work its date, which a publisher moves on every touch.
    static func activity(_ entry: FeedEntry) -> Date? {
        var dates = [entry.reply?.at, entry.receipt?.date, entry.work?.endedAt, entry.work?.deliveredAt]
        if entry.work == nil { dates.append(entry.date) }
        return dates.compactMap { $0 }.max()
    }

    /// The order a drag leaves: `ids` (the source's prioritised cards top first) with the one
    /// at `from` moved to before `to`, as `List.onMove` reports it.
    public static func moved(_ ids: [String], from: IndexSet, to: Int) -> [String] {
        var ids = ids
        let picked = from.sorted().map { ids[$0] }
        for index in from.sorted(by: >) { ids.remove(at: index) }
        let target = to - from.filter { $0 < to }.count
        ids.insert(contentsOf: picked, at: max(0, min(target, ids.count)))
        return ids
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
                events.append((1, FeedEvent(id: "answered:" + FeedThreads.exact(entry.id), at: reply.at, kind: .answered, by: "owner",
                                            text: summary, round: r)))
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

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
